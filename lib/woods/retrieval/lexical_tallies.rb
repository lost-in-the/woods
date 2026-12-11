# frozen_string_literal: true

require 'json'
require_relative '../atomic_file'
require_relative '../storage_identity'
require_relative 'lexical_index'

module Woods
  module Retrieval
    # Precomputed per-generation lexical tallies (WDS-118).
    #
    # Stored as compact JSON (`lexical_tallies.json`) inside each generation's
    # payload with a single sorted vocabulary table so every term string is
    # serialized once and shared as a frozen interned String across all
    # documents on load. Each document entry records its `LexicalIndex.field_digest`
    # and flat `[vocab_idx, count, ...]` lists for each indexed field.
    #
    # Readers verify the format version, `LexicalIndex.configuration_key`, and
    # each unit's `field_digest`, seamlessly falling back to live tokenization
    # on any mismatch, missing entry, or unreadable file.
    module LexicalTallies
      FILENAME = 'lexical_tallies.json'
      FORMAT_VERSION = 1
      FIELDS = LexicalIndex::FIELD_WEIGHTS.keys.freeze

      # Reader-side lookup table decoded from a generation's `lexical_tallies.json`.
      class Table
        def initialize(vocab:, documents:)
          @vocab = vocab
          @documents = documents
        end

        # @param key [String] StorageIdentity key
        # @param digest [String] raw SHA-256 from {LexicalIndex.field_digest}
        # @return [Array(Hash, Array, Hash), nil] `[fields, terms, lengths]` or nil on miss/mismatch
        def fetch(key, digest)
          raw = @documents[key]
          return nil unless raw.is_a?(Array) && raw.size == FIELDS.size + 1
          return nil unless raw[0] == digest.unpack1('H*')

          decode_entry(raw)
        end

        private

        def decode_entry(raw)
          fields = {}
          lengths = {}
          seen_terms = {}
          vocab_size = @vocab.size

          FIELDS.each_with_index do |field, idx|
            pairs = raw[idx + 1]
            return nil unless pairs.is_a?(Array) && pairs.size.even?

            counts, length = decode_field(pairs, vocab_size, seen_terms)
            return nil unless counts

            fields[field] = counts
            lengths[field] = length
          end

          [fields.freeze, seen_terms.keys.freeze, lengths.freeze]
        end

        def decode_field(pairs, vocab_size, seen_terms)
          counts = {}
          length = 0
          i = 0
          while i < pairs.size
            term_id = pairs[i]
            count = pairs[i + 1]
            return [nil, 0] unless valid_pair?(term_id, count, vocab_size)

            term = @vocab[term_id]
            counts[term] = count
            seen_terms[term] = true
            length += count
            i += 2
          end
          [counts.freeze, length]
        end

        def valid_pair?(term_id, count, vocab_size)
          term_id.is_a?(Integer) && term_id >= 0 && term_id < vocab_size &&
            count.is_a?(Integer) && count.positive?
        end
      end

      module_function

      # Parse and validate a persisted `lexical_tallies.json` payload.
      #
      # @param content [String, nil] raw JSON bytes
      # @param configuration_key [String] expected {LexicalIndex.configuration_key}
      # @return [Table, nil]
      def load(content, configuration_key: LexicalIndex.configuration_key)
        return nil unless content.is_a?(String) && !content.empty?

        data = JSON.parse(content, freeze: true)
        return nil unless valid_payload?(data, configuration_key)

        Table.new(vocab: data['vocab'], documents: data['documents'])
      rescue JSON::ParserError, TypeError
        nil
      end

      # Build a complete serialized payload from an enumerable of `[key, unit]`
      # pairs (where `unit` is a JSON Hash or an {ExtractedUnit}).
      #
      # @param units [Hash, Enumerable]
      # @param configuration_key [String]
      # @return [Hash]
      def build_from_units(units, configuration_key: LexicalIndex.configuration_key)
        stems = {}
        entries = {}
        units.each do |key, unit|
          entries[key.to_s] = tokenize_unit(unit, stems)
        end
        encode_payload(entries, configuration_key)
      end

      # Incrementally update a previous `lexical_tallies.json` string, retaining
      # tallies for unchanged keys in `live_keys` and re-tokenizing only
      # `changed_units`. Returns nil if the previous content cannot be reused
      # (missing, corrupt, or built under a different configuration_key).
      #
      # @param previous_content [String, nil]
      # @param live_keys [Set<String>] every StorageIdentity key in the new generation
      # @param changed_units [Hash{String => Hash, ExtractedUnit}] newly extracted or
      #   missing units to tokenize
      # @param configuration_key [String]
      # @return [Hash, nil]
      def update(previous_content, live_keys:, changed_units:, configuration_key: LexicalIndex.configuration_key)
        data = parse_reusable_payload(previous_content, configuration_key)
        return nil unless data

        entries = retained_entries(data, live_keys, changed_units)
        return nil unless entries

        stems = {}
        changed_units.each do |key, unit|
          key_str = key.to_s
          entries[key_str] = tokenize_unit(unit, stems) if live_keys.include?(key_str)
        end
        if block_given? && entries.size < live_keys.size
          live_keys.each do |key|
            next if entries.key?(key)

            unit = yield(key)
            return nil unless unit

            entries[key] = tokenize_unit(unit, stems)
          end
        end
        return nil unless entries.size == live_keys.size

        encode_payload(entries, configuration_key)
      end

      # Write a compact JSON tally file atomically.
      #
      # @param path [Pathname, String]
      # @param payload [Hash]
      # @param durable [Boolean]
      # @return [void]
      def write(path, payload, durable: false)
        AtomicFile.write(path, JSON.generate(payload), durable: durable)
      end

      def parse_reusable_payload(content, configuration_key)
        return nil unless content.is_a?(String) && !content.empty?

        data = JSON.parse(content, freeze: true)
        valid_payload?(data, configuration_key) ? data : nil
      rescue JSON::ParserError, TypeError
        nil
      end

      def valid_payload?(data, configuration_key)
        data.is_a?(Hash) &&
          data['version'] == FORMAT_VERSION &&
          data['configuration_key'] == configuration_key &&
          data['vocab'].is_a?(Array) &&
          data['vocab'].all?(String) &&
          data['documents'].is_a?(Hash)
      end

      def retained_entries(data, live_keys, changed_units)
        vocab = data['vocab']
        vocab_size = vocab.size
        entries = {}
        data['documents'].each do |key, raw|
          next unless live_keys.include?(key)
          next if changed_units.key?(key)

          decoded = decode_raw_to_term_hashes(raw, vocab, vocab_size)
          return nil unless decoded

          entries[key] = decoded
        end
        entries
      end

      def decode_raw_to_term_hashes(raw, vocab, vocab_size)
        return nil unless raw.is_a?(Array) && raw.size == FIELDS.size + 1 && raw[0].is_a?(String)

        field_hashes = FIELDS.each_index.map do |idx|
          pairs = raw[idx + 1]
          return nil unless pairs.is_a?(Array) && pairs.size.even?

          counts = {}
          i = 0
          while i < pairs.size
            term_id = pairs[i]
            count = pairs[i + 1]
            return nil unless term_id.is_a?(Integer) && term_id >= 0 && term_id < vocab_size &&
                              count.is_a?(Integer) && count.positive?

            counts[vocab[term_id]] = count
            i += 2
          end
          counts
        end
        [raw[0], field_hashes]
      end

      def tokenize_unit(unit, stems)
        values = LexicalIndex.field_values(normalize_unit(unit))
        digest_hex = LexicalIndex.field_digest(values).unpack1('H*')
        field_hashes = FIELDS.map { |field| LexicalIndex.tokenize_value(values[field], stems).tally }
        [digest_hex, field_hashes]
      end

      def normalize_unit(unit)
        return unit if unit.is_a?(Hash)

        meta = unit.metadata.is_a?(Hash) ? unit.metadata : {}
        runtime_meta = {}
        LexicalIndex::RUNTIME_FIELDS.each do |field|
          sym = field.to_sym
          if meta.key?(field)
            runtime_meta[field] = meta[field]
          elsif meta.key?(sym)
            runtime_meta[field] = meta[sym]
          end
        end
        {
          'type' => utf8_string(unit.type.to_s),
          'identifier' => utf8_string(unit.identifier.to_s),
          'file_path' => utf8_string(unit.file_path),
          'source_code' => utf8_string(unit.source_code),
          'metadata' => runtime_meta.empty? ? {} : JSON.parse(JSON.generate(runtime_meta)),
          'dependencies' => unit.dependencies.nil? ? nil : JSON.parse(JSON.generate(unit.dependencies))
        }
      end

      def utf8_string(value)
        return nil if value.nil?

        str = value.to_s
        return str if str.encoding == Encoding::UTF_8
        return str.encode(Encoding::UTF_8) if str.encoding == Encoding::US_ASCII

        JSON.parse(JSON.generate(str))
      end

      def encode_payload(entries, configuration_key)
        vocab = collect_sorted_vocab(entries)
        term_to_id = {}
        vocab.each_with_index { |term, idx| term_to_id[term] = idx }

        documents = {}
        entries.keys.sort.each do |key|
          digest_hex, field_hashes = entries[key]
          encoded_fields = field_hashes.map { |counts| encode_counts(counts, term_to_id) }
          documents[key] = [digest_hex, *encoded_fields]
        end

        {
          'version' => FORMAT_VERSION,
          'configuration_key' => configuration_key,
          'vocab' => vocab,
          'documents' => documents
        }
      end

      def collect_sorted_vocab(entries)
        terms = {}
        entries.each_value do |_digest_hex, field_hashes|
          field_hashes.each do |counts|
            counts.each_key { |term| terms[term] = true }
          end
        end
        terms.keys.sort
      end

      def encode_counts(counts, term_to_id)
        pairs = counts.map { |term, count| [term_to_id.fetch(term), count] }
        pairs.sort_by!(&:first)
        pairs.flatten(1)
      end
    end
  end
end
