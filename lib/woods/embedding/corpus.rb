# frozen_string_literal: true

require 'json'
require_relative '../atomic_file'
require_relative '../generation'
require_relative '../index_file'

module Woods
  class Error < StandardError; end unless defined?(Woods::Error)

  module Embedding
    # Collect the complete extraction input before an embedding run can mutate
    # stores. Native publications use their authoritative listings, never a glob
    # that could mistake a missing/corrupt payload for intentional deletion.
    class Corpus
      class Incomplete < Woods::Error; end

      def initialize(output_dir)
        @output_dir = output_dir.to_s
      end

      def load
        native? ? published_units : legacy_units
      rescue IOError, SystemCallError, JSON::ParserError, EncodingError, ArgumentError => e
        raise Incomplete, "Embedding input incomplete: #{IndexFile.failure_detail(e)}. " \
                          'Repair or rebuild extraction before embedding.', cause: IndexFile.failure_cause(e)
      end

      private

      def native?
        path = File.join(@output_dir, Generation::FILENAME)
        if File.exist?(path)
          text = IndexFile.read(@output_dir, Generation::FILENAME)
          marker = Woods::IndexFile.parse_json(text, Generation::FILENAME, expect: Hash)
          raise IOError, 'invalid generation marker' unless marker.is_a?(Hash)
        end

        if !marker || marker['payload'].nil?
          if File.directory?(File.join(@output_dir, 'payloads'))
            raise IOError, 'missing publication pointer beside payloads'
          end

          return false
        end

        validate_marker(marker)
        true
      end

      def validate_marker(marker)
        strings_valid = %w[payload token].all? { |key| marker[key].is_a?(String) && !marker[key].empty? }
        return if strings_valid && marker['number'].is_a?(Integer) && marker['number'].positive?

        raise IOError, 'invalid published generation marker'
      end

      def published_units
        require_relative '../mcp/index_reader'

        reader = MCP::IndexReader.new(@output_dir)
        reader.with_pinned_generation do
          # Generation's compatibility fallback to the root is useful for
          # readers, but cannot prove completeness for destructive reconciliation.
          if reader.payload_dir.expand_path == Pathname.new(@output_dir).expand_path
            raise IOError,
                  'published payload missing or invalid'
          end

          validate_counts(reader.manifest)
          reader.each_unit.to_a
        end
      end

      def validate_counts(manifest)
        counts = manifest.is_a?(Hash) && manifest['counts']
        valid = counts.is_a?(Hash) && counts.all? do |dir, count|
          MCP::IndexReader::TYPE_DIRS.include?(dir) && count.is_a?(Integer) && count >= 0
        end
        raise IOError, 'invalid published manifest counts' unless valid
      end

      # Pre-pointer indexes may use arbitrary filenames and have no manifest
      # or authoritative listing. Keep that input contract, but never silently
      # omit unreadable JSON before reconciling persisted identities: a match
      # the index read refuses (a symlink, a non-regular file) makes the input
      # incomplete rather than being skipped.
      def legacy_units
        refuse_linked_directories!
        Dir.glob('**/*.json', base: @output_dir.to_s).filter_map do |relative|
          next if relative.start_with?('dumps/', 'payloads/') || File.basename(relative) == 'checkpoint.json'

          data = Woods::IndexFile.parse_json(IndexFile.read(@output_dir, relative), relative)
          data if data.is_a?(Hash) && data.key?('type') && data.key?('identifier')
        end
      end

      # `**` never descends a linked directory, so the units under one would
      # be left out without a word. Name it instead. dumps/ (and payloads/)
      # are not embedding input, and the layout lets them be contained links.
      #
      # @raise [IndexFile::Refused]
      def refuse_linked_directories!
        Dir.glob('**/*', File::FNM_DOTMATCH, base: @output_dir.to_s).each do |relative|
          next if %w[dumps payloads].include?(relative) || relative.start_with?('dumps/', 'payloads/')

          path = File.join(@output_dir.to_s, relative)
          raise IndexFile::Refused.new(:symlink, relative) if File.symlink?(path) && File.directory?(path)
        end
      end
    end
  end
end
