# frozen_string_literal: true

require 'json'
require_relative '../atomic_file'
require_relative '../index_file'
require_relative '../extraction/inode_cache'
require_relative 'registry'
require_relative 'selector'
require_relative 'collector'

module Woods
  module SourceReferences
    # Generation-local candidate evidence and the edges this pass added. Source
    # bytes never belong here. Replacing the file must not mutate a hardlinked
    # seed belonging to the previously published generation.
    # Keep the closed schema beside its I/O boundary: neither half may accept a
    # cache that the other half cannot safely publish or replay.
    class Cache # rubocop:disable Metrics/ClassLength
      class Invalid < StandardError; end

      # Older JSON parsers pass pairs through #[]=; newer ones must also use
      # allow_duplicate_key: false before constructing custom objects. A plain
      # builder avoids optimized Hash writes and returns ordinary consumer data.
      class UniqueObject
        attr_reader :data

        def initialize
          @data = {}
        end

        def []=(key, value)
          raise Invalid, 'Source reference cache contains a duplicate JSON key' if @data.key?(key)

          @data[key] = unwrap(value)
        end

        def unwrap(value)
          case value
          when UniqueObject then value.data
          when Array then value.map { |item| unwrap(item) }
          else value
          end
        end
      end
      private_constant :UniqueObject

      FILE_NAME = 'source_references.json'
      # Analysis record groups and the validator of each record.
      CHECKS = { 'declarations' => :declaration!, 'references' => :reference!, 'skipped' => :skipped!,
                 'macros' => :macro! }.freeze
      VERSION = 10
      # Edge labels owned and reconciled by the reference pass.
      PASS_VIAS = %w[code_reference include extend constant_registry].freeze
      MAX_BYTES = 64 * 1024 * 1024
      MAX_FILES = 100_000
      MAX_OWNERS = 200_000
      MAX_RECORDS = 1_000_000
      MAX_NESTING = 128
      MAX_STRING_BYTES = 4096
      MAX_LINE = 1_000_000_000
      IDENTITY = /\A[0-9a-f]{64}\z/
      TYPES = Registry::TYPES.map(&:to_s).freeze
      SKIP_REASONS = %w[dynamic_declaration dynamic_superclass dynamic_constant_path unowned_reference
                        dynamic_singleton_scope dynamic_method_owner].freeze

      class << self
        def inode_cache
          @inode_cache ||= Woods::Extraction::InodeCache.new(max_entries: 8)
        end

        # @param path [String, Pathname] cache in one generation payload
        # @return [Hash, nil] validated evidence, or nil only when absent
        # @raise [Invalid] unreadable, unsupported or invalid cache
        def read(path)
          return unless regular_file?(path)

          data = JSON.parse(read_bytes(path), object_class: UniqueObject, allow_duplicate_key: false)
          data = data.data if data.is_a?(UniqueObject)
          validate!(data)
          data
        rescue JSON::ParserError, EncodingError, SystemCallError, IOError => e
          raise Invalid, "Cannot read source reference cache: #{e.class}", cause: IndexFile.failure_cause(e)
        end

        # Read-only cached variant used by internal extraction passes. Returns a
        # deep-frozen validated Hash and reuses it across hardlinked generations
        # when the open file descriptor's inode identity matches.
        #
        # @param path [String, Pathname]
        # @return [Hash, nil] deep-frozen validated evidence, or nil when absent
        # @raise [Invalid] unreadable, unsupported or invalid cache
        def read_frozen(path)
          return unless regular_file?(path)

          st = open_for_read(path) do |file|
            opened = verify_open_stat!(file)
            cached = inode_cache.fetch(opened)
            return cached if cached

            opened
          end
          data = read(path)
          data && inode_cache.store(st, data, freeze: true)
        rescue JSON::ParserError, EncodingError, SystemCallError, IOError => e
          raise Invalid, "Cannot read source reference cache: #{e.class}", cause: IndexFile.failure_cause(e)
        end

        def open_for_read(path, &block)
          flags = File::RDONLY | File::NONBLOCK
          flags |= File::NOFOLLOW if defined?(File::NOFOLLOW)
          File.open(path, flags, &block)
        end
        private :open_for_read

        def verify_open_stat!(file)
          st = file.stat
          raise Invalid, 'Source reference cache must be a regular file' unless st.file?
          raise Invalid, 'Source reference cache exceeds size limit' if st.size > MAX_BYTES

          st
        end
        private :verify_open_stat!

        # @param path [String, Pathname] destination within the new payload
        # @param data [Hash] versioned candidate and pass-owned edge evidence
        # @return [void]
        # @raise [Invalid] unsupported or invalid cache; previous bytes survive
        def write(path, data)
          write_with_durability(path, data, durable: true)
        end

        # Write the cache with an explicit durability flag (used by staged
        # payload writers that issue a single `syncfs` barrier before publish).
        #
        # @param path [String, Pathname] destination within the new payload
        # @param data [Hash] versioned candidate and pass-owned edge evidence
        # @param durable [Boolean] whether to fsync this file immediately
        # @param validate [Boolean] validate schema before writing (false only for Pass-built data)
        # @param cache_frozen [Boolean] deep-freeze and cache written inode for read_frozen
        # @return [void]
        # @raise [Invalid] unsupported or invalid cache; previous bytes survive
        def write_with_durability(path, data, durable:, validate: true, cache_frozen: false)
          validate!(data) if validate
          bytes = JSON.generate(data)
          raise Invalid, 'Source reference cache exceeds size limit' if bytes.bytesize > MAX_BYTES

          regular_file?(path)
          AtomicFile.write(path, bytes, durable: durable)
          cache_written_inode(path, data) if cache_frozen
        rescue JSON::GeneratorError, EncodingError => e
          raise Invalid, "Cannot encode source reference cache: #{e.class}"
        end

        def cache_written_inode(path, data)
          stat = File.lstat(path)
          inode_cache.store(stat, data, freeze: true) if stat.file?
        rescue SystemCallError
          nil
        end
        private :cache_written_inode

        private

        def regular_file?(path)
          stat = File.lstat(path)
          raise Invalid, 'Source reference cache must be a regular file, not a symlink' unless stat.file?

          true
        rescue Errno::ENOENT
          false
        end

        def read_bytes(path)
          open_for_read(path) do |file|
            verify_open_stat!(file)
            bytes = (file.read(MAX_BYTES + 1) || '').force_encoding(Encoding::UTF_8)
            raise Invalid, 'Source reference cache exceeds size limit' if bytes.bytesize > MAX_BYTES
            raise Invalid, 'Source reference cache is not UTF-8' unless bytes.valid_encoding?

            bytes
          end
        end

        def validate!(data)
          require!(data.is_a?(Hash) && data['version'].instance_of?(Integer) && data['version'] == VERSION,
                   'unsupported version')
          shape!(data, %w[version callers files owners])
          callers!(data['callers'])
          files = data['files']
          require!(files.is_a?(Hash) && files.size <= MAX_FILES, 'invalid files or file limit')
          records = 0
          files.each { |path, record| records = bounded_count(records + file!(path, record)) }
          owners!(data['owners'], files, records)
        end

        # Canonical form only: the pass compares this map for equality.
        def callers!(callers)
          valid = callers.is_a?(Hash) && callers.all? do |caller, targets|
            TYPES.include?(caller) && targets.is_a?(Array) && !targets.empty? &&
              (targets - TYPES).empty? && targets == targets.uniq.sort
          end
          require!(valid, 'invalid caller policy')
        end

        def file!(path, record)
          path!(path)
          shape!(record, %w[identity analysis])
          require!(record['identity'].is_a?(String) && IDENTITY.match?(record['identity']), 'invalid identity')
          analysis!(record['analysis'])
        end

        def analysis!(analysis)
          shape!(analysis, %w[declarations references skipped macros parse_error], %w[dispatch])
          groups = CHECKS.keys.to_h { |key| [key, records!(analysis[key])] }
          dispatch = records!(analysis.fetch('dispatch', []))
          dispatch.each { |record| dispatch!(record) }
          total = groups.values.sum(&:size) + dispatch.size
          require!(total <= MAX_RECORDS, 'candidate record limit exceeded')
          groups.each { |key, records| records.each { |record| send(CHECKS.fetch(key), record) } }
          parse_error!(analysis['parse_error'], total)
          total
        end

        def dispatch!(record)
          shape!(record, %w[owner role], %w[name nesting])
          constant!(record['owner'])
          require!(%w[handler registry].include?(record['role']), 'invalid dispatch role')
          return unless record.key?('name') || record.key?('nesting')

          require!(record['role'] == 'registry', 'invalid registry candidate')
          constant!(record['name'], rooted: true)
          nesting!(record['nesting'])
          require!(record['nesting'].first == record['owner'], 'invalid registry owner')
        end

        def declaration!(record)
          shape!(record, %w[owner name kind nesting enclosing_nesting line end_line], %w[singleton_depth constructor])
          lexical_record!(record)
          if record.key?('constructor')
            require!(record['kind'] == 'class' && %w[Struct ::Struct Data ::Data].include?(record['constructor']),
                     'invalid value-class constructor')
          end
          require!(%w[class module].include?(record['kind']), 'invalid declaration kind')
          nesting!(record['enclosing_nesting'])
          line!(record['end_line'])
          require!(record['end_line'] >= record['line'], 'invalid declaration range')
        end

        def reference!(record)
          shape!(record, %w[owner name nesting line column length], %w[singleton_depth method mixin])
          lexical_record!(record)
          require!(record['column'].instance_of?(Integer) && record['column'].between?(0, MAX_LINE),
                   'invalid source column')
          require!(record['length'].instance_of?(Integer) && record['length'].between?(1, MAX_LINE),
                   'invalid source length')
          require!(Selector.valid?(record['method']), 'invalid method selector') if record.key?('method')
          require!(Collector::MIXIN_CALLS.include?(record['mixin']), 'invalid mixin') if record.key?('mixin')
        end

        def macro!(record)
          shape!(record, %w[owner macro name line column length])
          constant!(record['owner'])
          require!(Collector::MACROS.include?(record['macro']), 'invalid declaration macro')
          string!(record['name'])
          line!(record['line'])
          require!(record['column'].instance_of?(Integer) && record['column'].between?(0, MAX_LINE),
                   'invalid source column')
          require!(record['length'].instance_of?(Integer) && record['length'].between?(1, MAX_LINE),
                   'invalid source length')
        end

        def lexical_record!(record)
          constant!(record['owner'])
          constant!(record['name'], rooted: true)
          nesting!(record['nesting'])
          require!(record['nesting'].first == record['owner'], 'owner disagrees with lexical nesting')
          line!(record['line'])
          return unless record.key?('singleton_depth')

          depth = record['singleton_depth']
          require!(depth.instance_of?(Integer) && depth.between?(0, MAX_NESTING), 'invalid singleton depth')
        end

        def skipped!(record)
          shape!(record, %w[reason owner line])
          require!(SKIP_REASONS.include?(record['reason']), 'invalid skip reason')
          constant!(record['owner']) unless record['owner'].nil?
          line!(record['line'])
        end

        def parse_error!(error, total)
          return if error.nil?

          shape!(error, %w[message line])
          string!(error['message'])
          line!(error['line'])
          require!(total.zero?, 'parse failure contains partial records')
        end

        def owners!(owners, files, count)
          require!(owners.is_a?(Array) && owners.size <= MAX_OWNERS, 'invalid owners or owner limit')
          seen = {}
          owners.each do |owner|
            count = bounded_count(count + owner!(owner, files))
            identity = owner.values_at('type', 'identifier')
            require!(!seen.key?(identity), 'duplicate owner identity')
            seen[identity] = true
          end
        end

        def owner!(owner, files)
          shape!(owner, %w[type identifier file_path added], %w[file_paths])
          type!(owner['type'])
          constant!(owner['identifier'])
          path!(owner['file_path'])
          require!(files.key?(owner['file_path']), 'owner source is absent from files')
          contributor_paths!(owner, files) if owner.key?('file_paths')
          edges = records!(owner['added'])
          edges.each { |edge| edge!(edge) }
          require!(edges.uniq.size == edges.size, 'duplicate pass-owned edge')
          edges.size
        end

        def contributor_paths!(owner, files)
          paths = owner['file_paths']
          require!(paths.is_a?(Array) && paths.size > 1 && paths.uniq == paths &&
                   paths.first == owner['file_path'], 'invalid owner contributors')
          paths.each do |path|
            path!(path)
            require!(files.key?(path), 'owner contributor is absent from files')
          end
        end

        def edge!(edge)
          shape!(edge, %w[type target via])
          type!(edge['type'])
          constant!(edge['target'])
          require!(PASS_VIAS.include?(edge['via']), 'invalid pass-owned edge label')
        end

        def type!(type)
          require!(TYPES.include?(type), 'invalid constant-owned unit type')
        end

        def shape!(value, required, optional = [])
          require!(value.is_a?(Hash), 'invalid record shape')
          require!((required - value.keys).empty? && (value.keys - required - optional).empty?, 'invalid record keys')
        end

        def records!(value)
          require!(value.is_a?(Array) && value.size <= MAX_RECORDS, 'invalid candidate array or record limit')
          value
        end

        def bounded_count(count)
          require!(count <= MAX_RECORDS, 'candidate record limit exceeded')
          count
        end

        def nesting!(value)
          require!(value.is_a?(Array) && value.size <= MAX_NESTING, 'invalid lexical nesting')
          value.each { |name| constant!(name) }
        end

        def constant!(value, rooted: false)
          string!(value)
          valid = RuntimeLookup::CONSTANT.match?(value) && (rooted || !value.start_with?('::'))
          require!(valid, 'invalid constant name')
        end

        def path!(value)
          string!(value)
          segments = value.split('/', -1)
          valid = %w[app lib].include?(segments.first) && segments.size >= 2 && value.end_with?('.rb') &&
                  !value.include?('\\') && segments.none? { |part| part.empty? || %w[. ..].include?(part) }
          require!(valid, 'unsafe source path')
        end

        def string!(value)
          require!(value.is_a?(String) && value.valid_encoding? && !value.empty? &&
                   value.bytesize <= MAX_STRING_BYTES && !value.match?(/[\x00-\x1f\x7f]/), 'invalid evidence string')
        end

        def line!(value)
          require!(value.instance_of?(Integer) && value.between?(1, MAX_LINE), 'invalid source line')
        end

        def require!(condition, message)
          raise Invalid, "Invalid source reference cache: #{message}" unless condition
        end
      end
    end
  end
end
