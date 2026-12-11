# frozen_string_literal: true

require 'json'
require 'pathname'
require_relative '../index_file'

module Woods
  module Impact
    # Read only bounded JSON artifacts inside one already locked payload,
    # through {Woods::IndexFile}: the payload directory is the root (it may be
    # a link the published generation resolves inside the index), and a
    # symlink below it, a file that is not regular, or a path that leaves it
    # is refused with the path relative to the payload.
    class Artifacts
      MAX_BYTES = 16 * 1024 * 1024

      # @param reader [PublishedIndex] caller owns its retention lock
      def initialize(reader)
        @root = reader.payload_dir
      end

      # @param relative [String] payload-relative path
      # @return [Hash, Array] decoded JSON
      # @raise [IOError] when the artifact is absent, refused ({IndexFile::Refused}),
      #   over the byte budget, not UTF-8 or will not parse; the message names
      #   the payload-relative path and never the artifact's bytes
      def read(relative)
        raise IndexFile::Refused, :invalid unless relative.is_a?(String) && relative.end_with?('.json')

        content = IndexFile.open(@root, relative) do |file|
          raise IOError, "Impact artifact exceeds the byte budget: #{relative}" if file.size > MAX_BYTES

          file.binmode.read(MAX_BYTES + 1).to_s.force_encoding(Encoding::UTF_8)
        end
        raise IOError, "Impact artifact exceeds the byte budget: #{relative}" if content.bytesize > MAX_BYTES
        raise IOError, "Impact artifact has invalid UTF-8: #{relative}" unless content.valid_encoding?

        parse(content, relative)
      end

      private

      # JSON's own message quotes the bytes it stopped at, so it is not passed on.
      def parse(content, relative)
        Woods::IndexFile.parse_json(content, relative, expect: Hash)
      rescue JSON::ParserError
        raise IOError, "malformed index file: #{relative} (JSON::ParserError)", cause: nil
      end
    end
  end
end
