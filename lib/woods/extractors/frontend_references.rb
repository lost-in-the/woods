# frozen_string_literal: true

require 'set'
require 'strscan'
require 'prism'
require_relative 'comment_blanking'
require_relative 'js_module_registry'
require_relative '../source_file'

module Woods
  module Extractors
    # Links a component or template to the JavaScript modules it names.
    #
    # Server-rendered markup references frontend code by name: an Alpine
    # `x-data="dropdown"`, a Stimulus `data-controller="clipboard"`, a custom
    # element tag `<x-shipment-card>`. {Scanner} finds those names in ERB,
    # HAML, Phlex and ViewComponent source; {#apply_frontend_references}
    # resolves each through {JsModuleRegistry} into a `js_module` edge whose
    # `via` is the reference kind. A name no module registers produces no
    # edge and is listed under `metadata[:unresolved_frontend_references]`.
    #
    # @example
    #   include FrontendReferences
    #   apply_frontend_references(unit, source)
    #   unit.dependencies.last
    #   # => { type: :js_module, target: "app/javascript/alpine/dropdown.js", via: :alpine_data }
    module FrontendReferences
      # Scan names and literal actions independently using forward byte offsets.
      class Scanner
        KINDS = %w[alpine_data stimulus_controller custom_element].freeze

        # Where a reference can start. `data` and `controller` matter only as
        # hash keys (`data: { controller: "..." }`), braces track that hash.
        NAME_TRIGGER = /(?<![\w-])x[-_]data(?![\w-])|(?<![\w-])data[-_]controller(?![\w-])|\bdata\b|\bcontroller\b|
                   [{}<]|\bregister_element\b|^[ \t]*+%(?=[a-z])/x

        # `"x-data": "v"`, `x-data="v"`, `"x-data" => 'v'`; the value is group 2.
        ATTRIBUTE_VALUE = /["']?\s*+(=>|[=:])\s*+(?:"([^"]*+)"|'([^']*+)')/
        HASH_OPEN = /["']?\s*+(?::|=>)\s*+\{/
        TAG_NAME = /[a-z][a-z0-9]*+(?:-[a-z0-9]++)++(?![\w-])/
        ELEMENT_SYMBOL = /\s*+\(?\s*+:([a-z][a-z0-9_]*+)/
        ALPINE_NAME = /\A\s*+([A-Za-z_$][\w$]*+)\s*+(?:\(|\z)/
        STIMULUS_NAME = /\A[A-Za-z0-9_-]++\z/
        # Match whole keys before generic quoted values. A quoted attribute
        # can itself contain examples of data-action markup.
        ACTION_TOKEN = /
          (?<![\w-])(?<key>data-action|data_action|action|data|"data[-_]action"|'data[-_]action'|
                         "action"|'action'|"data"|'data')\s*+(?<operator>=>|[=:])\s*+(?<value>["'{])|
          (?:=>|[=:])\s*+(?<quoted>["'])|[{}()\[\]"']
        /x
        HTML_ACTION_END = %r{(?=[\s/>)]|\z)}
        DATA_HASH_ACTION_END = /\s*+[,}]/
        RUBY_ACTION_END = /[ \t]*+(?:[,}\])\n\r]|-?%>|\z)/
        STIMULUS_ACTION = /\A(?:(?:[\w:+.]++|-(?!>))++(?:@(?:window|document))?->)?
                           ([\w-]++)\#([A-Za-z_$][\w$]*+)(?::!?[\w-]++)*+\z/x

        # Literals and keywords that make `x-data` an anonymous scope
        # (`x-data="true"`, Phlex `"x-data": true`), never a component name.
        ALPINE_NON_NAMES = %w[
          true false null undefined this NaN Infinity new typeof void delete in instanceof
          function class async await yield return if else for while do switch case default
          break continue try catch finally throw var let const import export super with
        ].to_set.freeze

        # A source with none of these has no reference; most have none.
        CANDIDATE = /x[-_]data|controller|register_element|[<%][a-z][a-z0-9]*+-/

        # A `controller:` key counts only this close to its `data: {`.
        DATA_HASH_SPAN = 2_000
        MAX_NESTING = 256

        # @param source [String] template or component source
        # @return [Hash{String => Array<String>}] sorted names per kind
        def self.scan(source)
          new(source).scan
        end

        # @param source [String]
        def initialize(source)
          text = source.to_s
          text = text.scrub('?') unless text.valid_encoding?
          @scanner = StringScanner.new(text)
          @found = KINDS.to_h { |kind| [kind, []] }
          @braces = []
          @actions = {}
        end

        attr_reader :actions

        # @return [Hash{String => Array<String>}]
        def scan
          scan_actions if @scanner.string.include?('action')
          return @found unless @scanner.string.match?(CANDIDATE)

          handle(@scanner.matched) while @scanner.skip_until(NAME_TRIGGER)
          @found.transform_values { |names| names.uniq.sort }
        end

        private

        def handle(trigger)
          case trigger
          when '{' then open_brace(:other)
          when '}' then @braces.pop
          when 'data' then open_brace(:data) if @scanner.skip(HASH_OPEN)
          when 'controller' then scan_data_key
          when 'register_element' then scan_registered_element
          when /data\z/ then scan_alpine(trigger)
          when /controller\z/ then scan_stimulus(attribute_value(trigger))
          else scan_tag # `<` or a HAML `%`
          end
        end

        def open_brace(kind)
          @braces.clear if @braces.size >= MAX_NESTING
          @braces.push([kind, @scanner.pos])
        end

        # The quoted value after an attribute or key name. An underscore name
        # (`x_data`) is a Ruby keyword argument, so `=` there is an assignment
        # to a local, not an attribute.
        def attribute_value(trigger)
          return nil unless @scanner.skip(ATTRIBUTE_VALUE)
          return nil if trigger.include?('_') && @scanner[1] == '='

          @scanner[2] || @scanner[3]
        end

        def scan_alpine(trigger)
          name = attribute_value(trigger)&.match(ALPINE_NAME)
          @found['alpine_data'] << name[1] if name && !ALPINE_NON_NAMES.include?(name[1])
        end

        def scan_stimulus(value)
          literal_text(value.to_s).split.each do |name|
            @found['stimulus_controller'] << name if name.match?(STIMULUS_NAME)
          end
        end

        # Replace each expression with a character that invalidates its
        # entire token without adding a whitespace boundary.
        def literal_text(value)
          return value unless value.include?('<%') || value.include?('#{')

          text = +''
          dynamic = StringScanner.new(value)
          until dynamic.eos?
            text << if skip_interpolation?(dynamic)
                      '!'
                    else
                      dynamic.scan(/[^<#]++|[<#]/)
                    end
          end
          text
        end

        def skip_interpolation?(scanner)
          if scanner.skip(/<%/)
            scanner.skip_until(/%>/) || scanner.terminate
          elsif scanner.skip(/#\{/)
            skip_ruby_interpolation(scanner)
          else
            return false
          end
          true
        end

        def skip_ruby_interpolation(scanner)
          depth = 1
          quote = nil
          while scanner.skip_until(/\\.|[{}'"`]/m)
            token = scanner.matched
            if quote
              quote = nil if token == quote
              next
            end

            case token
            when '{' then depth += 1
            when '}'
              depth -= 1
              return if depth.zero?
            when "'", '"', '`' then quote = token
            end
          end
          scanner.terminate
        end

        # `controller: "name"` directly inside a `data: { ... }` hash.
        def scan_data_key
          return unless in_data_hash?

          value = @scanner.skip(ATTRIBUTE_VALUE) && @scanner[1] != '=' && (@scanner[2] || @scanner[3])
          scan_stimulus(value) if value
        end

        def in_data_hash?
          kind, opened_at = @braces.last
          kind == :data && @scanner.pos - opened_at <= DATA_HASH_SPAN
        end

        # Only a data hash stores its opening byte offset. A nested hash,
        # call or array masks that offset until its closing delimiter.
        def scan_actions
          @action_reader = StringScanner.new(@scanner.string)
          stack = []
          while @action_reader.skip_until(ACTION_TOKEN)
            token = @action_reader.matched
            if @action_reader[:value] == '{'
              stack.push(@action_reader[:key].delete(%q("')) == 'data' ? @action_reader.pos : nil)
            elsif @action_reader[:value] || @action_reader[:quoted]
              scan_action_value(stack.last)
            elsif ['"', "'"].include?(token)
              skip_quoted_value(token) if stack.any?
            elsif '([{'.include?(token)
              stack.push(nil)
            else
              stack.pop
            end
            stack.clear if stack.size >= MAX_NESTING
          end
        end

        def scan_action_value(data_start)
          key = @action_reader[:key]
          operator = @action_reader[:operator]
          quote = @action_reader[:value] || @action_reader[:quoted]
          ending = action_ending(key, operator, data_start) if key
          return skip_quoted_value(quote) unless ending

          value = read_action_value(quote == '"' ? /"/ : /'/)
          return unless value && @action_reader.match?(ending)

          value.split.each do |descriptor|
            match = STIMULUS_ACTION.match(descriptor)
            @actions[descriptor] = { descriptor: descriptor, controller: match[1], method: match[2] } if match
          end
        end

        def action_ending(key, operator, data_start)
          return HTML_ACTION_END if key == 'data-action' && operator == '='
          return if operator == '=' || key == 'data-action'

          case key.delete(%q("'))
          when 'data-action', 'data_action' then RUBY_ACTION_END
          when 'action'
            return unless data_start && @action_reader.pos - data_start <= DATA_HASH_SPAN

            before = @action_reader.pos - @action_reader.matched_size - 1
            text = @action_reader.string
            before -= 1 if text.getbyte(before) == 58 # optional symbol prefix
            before -= 1 while before >= data_start && /\s/.match?(text.byteslice(before, 1).b)
            DATA_HASH_ACTION_END if before == data_start - 1 || text.getbyte(before) == 44
          end
        end

        # Skip unrelated strings without copying their contents. A tooltip
        # can contain literal angle brackets as well as action examples.
        def skip_quoted_value(quote)
          pattern = quote == '"' ? /[^"\\<#]++|./m : /[^'\\<#]++|./m
          until @action_reader.eos?
            next if skip_interpolation?(@action_reader) || @action_reader.skip(/\\./m)

            return if @action_reader.scan(pattern) == quote
          end
        end

        # Blank dynamic fragments without splitting their surrounding token.
        # The value cursor advances even on failure, so nested or unterminated
        # values cannot make us reread the same text for another action key.
        def read_action_value(quote)
          value = +''
          until @action_reader.eos?
            if skip_interpolation?(@action_reader) || @action_reader.skip(/\\./m)
              value << '?' # Invalid even inside a negated option such as :!passive.
            elsif @action_reader.skip(quote)
              return value
            elsif @action_reader.peek(1) == '<'
              return nil
            else
              value << @action_reader.scan(/[^\\'"<#]++|./m)
            end
          end
          nil
        end

        def scan_tag
          tag = @scanner.scan(TAG_NAME)
          @found['custom_element'] << tag if tag
        end

        # Phlex `register_element :x_shipment_card` renders `<x-shipment-card>`.
        def scan_registered_element
          return unless @scanner.skip(ELEMENT_SYMBOL)

          tag = @scanner[1].tr('_', '-')
          @found['custom_element'] << tag if tag.include?('-')
        end
      end

      # Shared run snapshot supplying the {JsModuleRegistry} used to resolve
      # frontend references. Assign before the first consumer use
      # ({#apply_frontend_references}); leaving it unset or `nil` falls back to
      # standalone {JsModuleRegistry.current}.
      #
      # @param value [JsModuleRegistry::Snapshot, nil]
      # @return [JsModuleRegistry::Snapshot, nil]
      attr_writer :js_registry_snapshot

      # Add a `js_module` edge for each frontend name +source+ references and
      # record the names no module registers. A component's sidecar template
      # (`metadata[:sidecar_template]`, root-relative) is scanned too.
      #
      # @param unit [ExtractedUnit] component or template unit, mutated
      # @param source [String] the source to scan
      # @return [ExtractedUnit]
      def apply_frontend_references(unit, source)
        scanner = Scanner.new(frontend_scannable(source, unit.file_path))
        references = scanner.scan
        actions = scanner.actions
        if (sidecar = sidecar_template_source(unit))
          sidecar_scanner = Scanner.new(sidecar)
          references = references.merge(sidecar_scanner.scan) { |_kind, a, b| (a + b).uniq.sort }
          actions = actions.merge(sidecar_scanner.actions)
        end
        unit.metadata[:stimulus_actions] = resolve_stimulus_actions(actions) if actions.any?
        return unit if references.each_value.all?(&:empty?)

        edges, unresolved = resolve_frontend_references(references)
        unit.dependencies = (unit.dependencies + edges).uniq { |dep| dep.values_at(:type, :target, :via) }
        unit.metadata[:unresolved_frontend_references] = unresolved if unresolved.any?
        unit
      end

      private

      # Standalone extractors load their own registry on first use.
      def frontend_registry
        @frontend_registry ||= @js_registry_snapshot&.registry || JsModuleRegistry.current
      end

      # @return [String, nil] the sidecar template's contents, comments blanked,
      #   when the unit names one that exists
      def sidecar_template_source(unit)
        relative = unit.metadata.is_a?(Hash) && unit.metadata[:sidecar_template]
        return nil unless relative.is_a?(String) && defined?(Rails) && Rails.root

        path = Rails.root.join(relative)
        CommentBlanking.blank(SourceFile.read(path), relative) if File.file?(path)
      rescue SystemCallError
        nil
      end

      # The source with its comments blanked, so a commented-out reference
      # produces no edge. Ruby keeps its heredoc text, unlike
      # {CommentBlanking.ruby}: a component's inline template is a heredoc,
      # and its markup is exactly what this scan reads.
      #
      # @param source [String]
      # @param file_path [String, nil] decides the comment syntax
      # @return [String]
      def frontend_scannable(source, file_path)
        return CommentBlanking.blank(source, file_path) unless File.extname(file_path.to_s) == '.rb'

        blanked = String.new(encoding: Encoding::BINARY)
        position = 0
        Prism.parse_comments(source).each do |comment|
          start = comment.location.start_offset
          finish = comment.location.end_offset
          blanked << source.byteslice(position, start - position).b << source.byteslice(start...finish).b.tr("^\n", ' ')
          position = finish
        end
        (blanked << source.byteslice(position, source.bytesize - position).b).force_encoding(source.encoding)
      end

      def resolve_stimulus_actions(actions)
        actions.sort.map do |_descriptor, action|
          action.merge(module: frontend_registry.resolve('stimulus_controller', action.fetch(:controller)))
        end
      end

      def resolve_frontend_references(references)
        edges = []
        unresolved = []
        references.each do |kind, names|
          names.each do |name|
            target = frontend_registry.resolve(kind, name)
            if target
              edges << { type: :js_module, target: target, via: kind.to_sym }
            else
              unresolved << { kind: kind, name: name }
            end
          end
        end
        [edges, unresolved]
      end
    end
  end
end
