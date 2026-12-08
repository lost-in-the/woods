# frozen_string_literal: true

require 'digest'
require 'fileutils'
require 'json'
require 'pathname'
require_relative '../atomic_file'
require_relative '../extracted_unit'
require_relative '../model_name_cache'
require_relative '../version'

module Woods
  module Extractors
    # Content-addressed cross-run memo for {ModelExtractor} units (WDS-269).
    #
    # Full runs rebuild every model from scratch even when a Gemfile/migration/
    # branch change only touched a handful of files. Caching the expensive
    # per-model synthesis (concern inlining, Prism dependency scanning,
    # {CallbackAnalyzer}, {MethodEffects}, and semantic chunking) behind a
    # digest of every source, concern, schema, and live-reflection input cuts
    # repeated full-run model extraction sharply while preserving byte-for-byte
    # unit equivalence.
    #
    # Stored outside the published payload at `<output_dir>/.cache/model_unit_memo.json`
    # using a tagged JSON codec (never `Marshal.load`), and strictly contained
    # within `output_dir` without following symlinks.
    class ModelUnitMemo
      SCHEMA_VERSION = 1
      CACHE_DIR = '.cache'
      CACHE_FILE = 'model_unit_memo.json'
      SYM_TAG = '__w_sym__'
      HASH_TAG = '__w_hash__'

      class UnserializableValue < StandardError; end

      attr_reader :hits, :misses

      # Load an existing memo from `output_dir` if its envelope matches the
      # running Ruby, Rails, Woods version, extraction fingerprint, and live
      # model name set. Any missing, corrupt, symlink-escaping, or mismatched
      # file starts an empty memo rather than failing extraction.
      #
      # @param output_dir [String, Pathname]
      # @return [ModelUnitMemo]
      def self.load(output_dir)
        envelope = current_envelope
        entries = read_entries(output_dir, envelope)
        new(output_dir: output_dir, envelope: envelope, entries: entries)
      end

      # @return [Hash]
      def self.current_envelope
        rails_ver = defined?(Rails) && Rails.respond_to?(:version) ? Rails.version.to_s : ''
        raw_fp = Woods.configuration&.extraction_fingerprint
        fingerprint = raw_fp ? JSON.parse(JSON.generate(raw_fp)) : nil
        model_names = Array(Woods::ModelNameCache.model_names).map(&:to_s).sort
        {
          'schema_version' => SCHEMA_VERSION,
          'woods_version' => Woods::VERSION.to_s,
          'ruby_version' => RUBY_VERSION.to_s,
          'rails_version' => rails_ver,
          'extraction_fingerprint' => fingerprint,
          'model_names_digest' => Digest::SHA256.hexdigest(model_names.join("\0"))
        }
      end

      def self.read_entries(output_dir, expected_envelope)
        path = contained_cache_path(output_dir, create_dir: false)
        return {} unless path && File.file?(path) && !File.symlink?(path)

        raw = JSON.parse(File.read(path, encoding: 'UTF-8'))
        return {} unless raw.is_a?(Hash) && raw['envelope'] == expected_envelope

        entries = raw['entries']
        entries.is_a?(Hash) ? entries : {}
      rescue StandardError
        {}
      end
      private_class_method :read_entries

      # Resolve `<output_dir>/.cache/model_unit_memo.json` only when both
      # `.cache` and the target file stay strictly inside `output_dir` with no
      # symlink components.
      def self.contained_cache_path(output_dir, create_dir:)
        return nil unless output_dir

        root = output_dir.to_s
        return nil unless File.directory?(root) && !File.symlink?(root)

        real_root = File.realpath(root)
        cache_dir = File.join(real_root, CACHE_DIR)
        return nil if File.symlink?(cache_dir)

        if !File.exist?(cache_dir)
          return nil unless create_dir

          FileUtils.mkdir_p(cache_dir)
        elsif !File.directory?(cache_dir)
          return nil
        end

        real_cache = File.realpath(cache_dir)
        return nil unless real_cache == File.join(real_root, CACHE_DIR)

        target = File.join(real_cache, CACHE_FILE)
        return nil if File.symlink?(target)

        target
      rescue SystemCallError
        nil
      end

      def initialize(output_dir:, envelope:, entries: {})
        @output_dir = output_dir.to_s
        @envelope = envelope
        @entries = entries
        @next_entries = {}
        @dirty = false
        @hits = 0
        @misses = 0
      end

      # Look up a cached unit for `identifier` matching `digest`.
      #
      # @param identifier [String]
      # @param digest [String]
      # @param file_path [String, nil] live absolute source path for the current run
      # @return [ExtractedUnit, nil]
      def fetch(identifier, digest, file_path:)
        record = @entries[identifier]
        unless record.is_a?(Hash) && record['digest'] == digest && record['unit'].is_a?(Hash)
          @misses += 1
          return nil
        end

        unit = decode_unit(identifier, file_path, record['unit'])
        @next_entries[identifier] = record
        @hits += 1
        unit
      rescue StandardError
        @misses += 1
        nil
      end

      # Record a freshly extracted unit for future full runs. Skips caching
      # silently if the unit carries a non-JSON-representable Ruby object.
      #
      # @param identifier [String]
      # @param digest [String]
      # @param unit [ExtractedUnit]
      # @return [Boolean] whether the entry was stored
      def store(identifier, digest, unit)
        encoded = encode_unit(unit)
        @next_entries[identifier] = { 'digest' => digest, 'unit' => encoded }
        @dirty = true
        true
      rescue UnserializableValue
        false
      end

      # Persist the updated memo atomically when entries were added, changed,
      # or pruned compared to what was loaded.
      #
      # @return [Boolean] whether the cache file was written
      def save
        pruned = @entries.size != @next_entries.size
        return false unless @dirty || pruned

        path = self.class.contained_cache_path(@output_dir, create_dir: true)
        return false unless path

        payload = JSON.generate({ 'envelope' => @envelope, 'entries' => @next_entries })
        Woods::AtomicFile.write(path, payload)
        @entries = @next_entries
        @dirty = false
        true
      rescue StandardError
        false
      end

      # Canonical SHA-256 digest of a model's inputs. Raises
      # {UnserializableValue} if any input contains an unsupported Ruby object.
      #
      # @param inputs [Object]
      # @return [String]
      def self.digest_inputs(inputs)
        Digest::SHA256.hexdigest(JSON.generate(encode_value(inputs)))
      end

      def self.encode_value(value)
        case value
        when nil, true, false, Integer
          value
        when Float
          raise UnserializableValue, 'non-finite float' unless value.finite?

          value
        when String
          begin
            value.encode(Encoding::UTF_8)
          rescue EncodingError => e
            raise UnserializableValue, e.message
          end
        when Symbol
          { SYM_TAG => value.to_s }
        when Array
          value.map { |item| encode_value(item) }
        when Hash
          encode_hash(value)
        else
          raise UnserializableValue, "unsupported #{value.class}"
        end
      end

      def self.encode_hash(hash)
        if plain_string_hash?(hash)
          hash.transform_values { |val| encode_value(val) }
        else
          { HASH_TAG => hash.map { |k, v| [encode_value(k), encode_value(v)] } }
        end
      end

      def self.plain_string_hash?(hash)
        hash.each_key.all? { |k| k.is_a?(String) && !k.start_with?('__w_') }
      end

      def self.decode_value(value)
        case value
        when Array
          value.map { |item| decode_value(item) }
        when Hash
          decode_hash(value)
        else
          value
        end
      end

      def self.decode_hash(hash)
        return hash[SYM_TAG].to_sym if hash.size == 1 && hash.key?(SYM_TAG)

        if hash.size == 1 && hash.key?(HASH_TAG)
          return hash[HASH_TAG].each_with_object({}) do |(k, v), out|
            out[decode_value(k)] = decode_value(v)
          end
        end

        hash.transform_values { |val| decode_value(val) }
      end

      private

      def encode_unit(unit)
        {
          'namespace' => self.class.encode_value(unit.namespace),
          'source_code' => self.class.encode_value(unit.source_code),
          'metadata' => self.class.encode_value(unit.metadata),
          'dependencies' => self.class.encode_value(unit.dependencies),
          'chunks' => self.class.encode_value(unit.chunks)
        }
      end

      def decode_unit(identifier, file_path, data)
        unit = ExtractedUnit.new(type: :model, identifier: identifier, file_path: file_path)
        unit.namespace = self.class.decode_value(data['namespace'])
        unit.source_code = self.class.decode_value(data['source_code'])
        unit.metadata = self.class.decode_value(data['metadata'])
        unit.dependencies = self.class.decode_value(data['dependencies'])
        unit.chunks = self.class.decode_value(data['chunks'])
        unit
      end
    end
  end
end
