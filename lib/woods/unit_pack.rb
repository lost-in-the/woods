# frozen_string_literal: true

require 'digest'
require 'fileutils'
require 'json'
require 'pathname'
require 'securerandom'

module Woods
  # Single-file packed unit storage for a published generation (`units.pack`,
  # WDS-155).
  #
  # Binary layout (version 1):
  #   [0..7]                         8-byte header magic: "WDSPACK1"
  #   [8..footer_offset - 1]         Concatenated UTF-8 JSON payloads for each unit
  #   [footer_offset..trailer - 1]   UTF-8 JSON footer:
  #                                    { "version": 1,
  #                                      "entries": { "<dir>/<file>": [offset, length, sha16], ... },
  #                                      "indexes": { "<dir>": [ ..._index.json entries... ], ... } }
  #   [trailer..eof]                 24-byte trailer:
  #                                    uint64 BE footer_offset + uint64 BE footer_length + "1KCAPSDW"
  #
  # Readers open the pack once, validate header/trailer/span bounds, and fetch
  # any unit in O(1) via thread-safe `IO#pread` without touching per-unit files.
  module UnitPack
    FILE_NAME = 'units.pack'
    HEADER_MAGIC = 'WDSPACK1'.b.freeze
    TRAILER_MAGIC = '1KCAPSDW'.b.freeze
    TRAILER_SIZE = 24
    HEADER_SIZE = 8
    FORMAT_VERSION = 1

    # Writes a complete `units.pack` atomically via temp file + rename.
    class Writer
      def initialize(payload_dir, durable: false)
        @payload_dir = Pathname.new(payload_dir.to_s)
        @durable = durable
        @entries = {}
        @indexes = {}
      end

      # Write all units and per-directory index entries in deterministic sorted
      # order and rename the finished pack into `<payload_dir>/units.pack`.
      #
      # @param records [Array<Array(String, String, String)>] `[dir, filename, json_bytes]`
      # @param indexes [Hash{String => Array<Hash>}] `dir => _index.json entries`
      # @return [Pathname] path to `units.pack`
      def write(records:, indexes:)
        FileUtils.mkdir_p(@payload_dir)
        target = @payload_dir.join(FILE_NAME)
        tmp = @payload_dir.join(".#{FILE_NAME}.tmp.#{Process.pid}.#{SecureRandom.hex(6)}")

        File.open(tmp, File::WRONLY | File::CREAT | File::EXCL, 0o644) do |io|
          io.binmode
          write_stream(io, records, indexes)
          io.fsync if @durable
        end
        File.rename(tmp, target)
        target
      rescue StandardError
        FileUtils.rm_f(tmp) if tmp
        raise
      end

      private

      def write_stream(io, records, indexes)
        io.write(HEADER_MAGIC)
        offset = HEADER_SIZE

        records.sort_by { |dir, filename, _json| [dir, filename] }.each do |dir, filename, json|
          bytes = json.encode(Encoding::UTF_8).b
          io.write(bytes)
          sha16 = Digest::SHA256.hexdigest(bytes)[0, 16]
          @entries["#{dir}/#{filename}"] = [offset, bytes.bytesize, sha16]
          offset += bytes.bytesize
        end

        footer_bytes = JSON.generate({
                                       'version' => FORMAT_VERSION,
                                       'entries' => @entries,
                                       'indexes' => indexes.sort_by(&:first).to_h
                                     }).b
        io.write(footer_bytes)
        io.write([offset, footer_bytes.bytesize].pack('Q>Q>'))
        io.write(TRAILER_MAGIC)
      end
    end

    # Thread-safe random-access reader for `units.pack`.
    class Reader # rubocop:disable Metrics/ClassLength -- cohesive binary pack reader with strict validation
      attr_reader :path

      # Open and validate `<payload_dir>/units.pack`, or return nil when no pack
      # file exists in `payload_dir`. Raises `IOError` if a pack exists as a
      # symlink, non-regular file, or fails magic/bounds validation.
      #
      # @param payload_dir [Pathname, String]
      # @return [Reader, nil]
      def self.open(payload_dir)
        pack_path = File.join(payload_dir.to_s, FILE_NAME)
        stat = lstat_if_present(pack_path)
        return nil unless stat

        raise IOError, "symlink unit pack: #{FILE_NAME}" if stat.symlink?
        raise IOError, "non-regular unit pack: #{FILE_NAME}" unless stat.file?

        new(pack_path)
      end

      def self.lstat_if_present(path)
        File.lstat(path)
      rescue Errno::ENOENT
        nil
      end
      private_class_method :lstat_if_present

      def initialize(path)
        @path = path.to_s
        flags = File::RDONLY | File::BINARY
        flags |= File::NOFOLLOW if defined?(File::NOFOLLOW)
        @io = File.open(@path, flags)
        @io.binmode
        @stat = @io.stat
        raise IOError, "non-regular unit pack: #{FILE_NAME}" unless @stat.file?

        load_footer!
      rescue StandardError
        close
        raise
      end

      def close
        @io&.close
      rescue IOError
        nil
      ensure
        @io = nil
      end

      def closed?
        @io.nil? || @io.closed?
      end

      # @param dir [String]
      # @return [Boolean]
      def index?(dir)
        @indexes.key?(dir)
      end

      # @param dir [String]
      # @return [Array<Hash>]
      def read_index(dir)
        @indexes.fetch(dir, [])
      end

      # @param dir [String]
      # @param filename [String]
      # @return [Boolean]
      def unit?(dir, filename)
        @entries.key?("#{dir}/#{filename}")
      end

      # O(1) byte size of a packed unit without reading it.
      #
      # @param dir [String]
      # @param filename [String]
      # @return [Integer, nil]
      def unit_size(dir, filename)
        span = @entries["#{dir}/#{filename}"]
        span&.[](1)
      end

      # Stable identity token for `IndexReader#each_unit(reuse: ...)`.
      #
      # @param dir [String]
      # @param filename [String]
      # @return [Array, nil]
      def entry_identity(dir, filename)
        span = @entries["#{dir}/#{filename}"]
        return nil unless span

        [@stat.dev, @stat.ino, span[0], span[1], span[2]]
      end

      # Read and decode one unit's raw UTF-8 JSON bytes via `pread`.
      #
      # @param dir [String]
      # @param filename [String]
      # @return [String, nil] validated UTF-8 JSON string, or nil if absent
      def read_unit_bytes(dir, filename)
        span = @entries["#{dir}/#{filename}"]
        return nil unless span

        offset, length = span
        raw = @io.pread(length, offset)
        raise IOError, "short read in unit pack for #{dir}/#{filename}" unless raw && raw.bytesize == length

        utf8 = raw.force_encoding(Encoding::UTF_8)
        raise IOError, "invalid UTF-8 in unit pack for #{dir}/#{filename}" unless utf8.valid_encoding?

        utf8
      end

      # Read and parse one unit's JSON Hash via `pread`.
      #
      # @param dir [String]
      # @param filename [String]
      # @return [Hash, nil]
      def read_unit(dir, filename)
        utf8 = read_unit_bytes(dir, filename)
        utf8 ? JSON.parse(utf8) : nil
      end

      private

      def load_footer!
        size = @stat.size
        raise IOError, 'truncated unit pack' if size < HEADER_SIZE + TRAILER_SIZE
        raise IOError, 'invalid unit pack header' unless @io.pread(HEADER_SIZE, 0) == HEADER_MAGIC

        footer_offset, footer_length = parse_trailer!(@io.pread(TRAILER_SIZE, size - TRAILER_SIZE), size)
        footer_raw = @io.pread(footer_length, footer_offset).force_encoding(Encoding::UTF_8)
        raise IOError, 'invalid UTF-8 in unit pack footer' unless footer_raw.valid_encoding?

        validate_footer!(JSON.parse(footer_raw), footer_offset)
      end

      def parse_trailer!(trailer, size)
        raise IOError, 'invalid unit pack trailer' unless trailer.byteslice(16, 8) == TRAILER_MAGIC

        footer_offset, footer_length = trailer.unpack('Q>Q>')
        valid_bounds = footer_offset >= HEADER_SIZE &&
                       footer_length.positive? &&
                       footer_offset + footer_length + TRAILER_SIZE == size
        raise IOError, 'invalid unit pack footer bounds' unless valid_bounds

        [footer_offset, footer_length]
      end

      def validate_footer!(footer, footer_offset)
        unless footer.is_a?(Hash) && footer['version'] == FORMAT_VERSION &&
               footer['entries'].is_a?(Hash) && footer['indexes'].is_a?(Hash)
          raise IOError, 'invalid unit pack footer schema'
        end

        validate_entries!(footer['entries'], footer_offset)
        @entries = footer['entries']
        @indexes = footer['indexes']
      end

      def validate_entries!(entries, data_limit)
        entries.each do |key, span|
          raise IOError, "invalid unit pack entry span for #{key}" unless valid_entry_span?(key, span, data_limit)
        end
      end

      def valid_entry_span?(key, span, data_limit)
        return false unless key.is_a?(String) && span.is_a?(Array)

        offset, length = span
        return false unless offset.is_a?(Integer) && length.is_a?(Integer)

        offset >= HEADER_SIZE && length >= 0 && offset + length <= data_limit
      end
    end
  end
end
