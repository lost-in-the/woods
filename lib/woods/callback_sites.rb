# frozen_string_literal: true

require 'prism'
require_relative 'method_table'
require_relative 'parse_cache'

module Woods
  # Where each model callback (#817) and controller filter (#820) is
  # declared in a unit's published `source_code`: the line range of the
  # `before_save :name` or `before_action :name` style call, in
  # annotated-source coordinates (the same as `metadata.methods` and
  # `metadata.references`) with the file's own lines beside them
  # ({FileLines}), recorded on the entry as `declaration`. With the
  # method table it lets a reader tie a changed line to the lifecycle step or
  # filter it declares or defines.
  #
  # Declarations come from one Prism walk of the published text and of each
  # inlined concern block (as {MethodTable} decodes them). Only a literal
  # symbol argument is matched, and only when exactly one call site declares
  # that method for that callback type; a proc, a framework callback, a
  # metaprogrammed or ambiguous declaration keeps no `declaration`. Nothing
  # is executed.
  module CallbackSites
    MACRO = /\A(?:(?:prepend|append)_)?(?:before|after|around)_[a-z_]+\z/
    # Controller filter macros: the kind the filter chain reports.
    FILTER = /\A(?:(?:prepend|append)_)?(before|after|around)_(?:action|filter)\z/
    # Declarations whose runtime chain entry is an `after_commit`.
    COMMIT = /\Aafter_(?:create|update|destroy|save)_commit\z/

    module_function

    # Record declaration sites on the callbacks and filters of a unit about
    # to be written.
    #
    # @param unit [ExtractedUnit]
    # @return [void]
    def record(unit)
      callbacks = entries(unit, :callbacks)
      filters = entries(unit, :filters)
      return if callbacks.empty? && filters.empty?

      sites = call(unit.source_code)
      locator = FileLines.for(unit)
      sites.each_value { |found| found.each { |site| locator.annotate(site) } }
      callbacks.each { |callback| annotate(callback, sites, :type) }
      filters.each { |filter| annotate(filter, sites, :kind) }
    end

    # @param source [String, nil] published annotated source
    # @return [Hash{Array(String, String) => Array<Hash>}] [runtime type,
    #   method] (a filter's type is `filter:<kind>`) => every declaring call's
    #   `line` and `end_line`; empty when the source is absent or does not parse
    def call(source)
      return {} unless source.is_a?(String) && !source.empty?

      parsed = Woods::ParseCache.parse(source)
      return {} if parsed.errors.any?

      sites = Hash.new { |hash, key| hash[key] = [] }
      collect(parsed.value, 0, sites)
      collect_source_blocks(source, sites)
      sites
    end

    def collect_source_blocks(source, sites)
      MethodTable.source_blocks(source).each do |first_line, text, _name|
        merge_block_sites(sites, cached_block_sites(text), first_line - 1)
      end
    end

    def cached_block_sites(text)
      Woods::ParseCache.derive(:callback_sites_block, text) do
        block = Woods::ParseCache.parse(text)
        if block.errors.empty?
          found = Hash.new { |hash, key| hash[key] = [] }
          collect(block.value, 0, found)
          found.transform_values { |list| list.map(&:freeze).freeze }.freeze
        else
          {}.freeze
        end
      end
    end

    def merge_block_sites(sites, block_sites, offset)
      block_sites.each do |key, list|
        target = sites[key]
        list.each do |site|
          target << { 'line' => site['line'] + offset, 'end_line' => site['end_line'] + offset }
        end
      end
    end
    private_class_method :collect_source_blocks, :cached_block_sites, :merge_block_sites

    # @param name [String] the declaring macro
    # @return [String] the callback type the runtime chain reports for it
    def runtime_type(name)
      kind = name[FILTER, 1]
      return "filter:#{kind}" if kind
      return 'after_commit' if name.match?(COMMIT)

      name.delete_prefix('prepend_').delete_prefix('append_')
    end

    def entries(unit, key)
      list = unit.metadata[key] || unit.metadata[key.to_s]
      list.is_a?(Array) ? list.grep(Hash) : []
    end

    # @param entry [Hash] a callback (typed by `type`) or a filter (by `kind`)
    def annotate(entry, sites, type_key)
      symbol = entry.key?(:filter) || entry.key?(type_key)
      key = symbol ? :declaration : 'declaration'
      entry.delete(key)
      type = (entry[type_key] || entry[type_key.to_s]).to_s
      type = "filter:#{type}" if type_key == :kind
      filter = (entry[:filter] || entry['filter']).to_s
      found = sites.fetch([type, filter], [])
      entry[key] = found.first if found.size == 1
    end

    def collect(root, offset, sites)
      Visitor.new(offset, sites).visit(root)
    end

    # Finds receiverless callback macro calls with literal symbol arguments.
    class Visitor < Prism::Visitor
      def initialize(offset, sites)
        super()
        @offset = offset
        @sites = sites
      end

      # @param node [Prism::CallNode]
      # @return [void]
      def visit_call_node(node)
        if node.receiver.nil?
          name_str = node.name.name
          if name_str.start_with?('before_', 'after_', 'around_', 'prepend_', 'append_') && name_str.match?(MACRO)
            record(node)
          end
        end
        super
      end

      private

      def record(node)
        type = CallbackSites.runtime_type(node.name.to_s)
        site = { 'line' => node.location.start_line + @offset, 'end_line' => node.location.end_line + @offset }
        Array(node.arguments&.arguments).each do |argument|
          next unless argument.is_a?(Prism::SymbolNode) && argument.unescaped

          @sites[[type, argument.unescaped]] << site
        end
      end
    end
  end
end
