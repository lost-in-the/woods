# frozen_string_literal: true

require 'set'
require_relative '../ast/parser'
require_relative '../flow_analysis/operation_extractor'
require_relative 'line_neutralizer'
require_relative 'reference_patterns'
require_relative 'source_nesting'

module Woods
  module Extractors
    # Analyzes callback method bodies to detect side effects.
    #
    # Given a model's composite source code (with inlined concerns) and its
    # callback metadata, this analyzer finds each callback method body and
    # classifies its side effects: column writes, job enqueues, service calls,
    # mailer triggers, and database reads.
    #
    # @example
    #   analyzer = CallbackAnalyzer.new(
    #     source_code: model_source,
    #     column_names: %w[email status name]
    #   )
    #   enriched = analyzer.analyze(callback_hash)
    #   enriched[:side_effects][:columns_written] #=> ["email"]
    #
    class CallbackAnalyzer
      # Database query methods that indicate a read operation.
      DB_READ_METHODS = %w[find where pluck first last].freeze

      # Methods that write a single column, taking column name as first argument.
      SINGLE_COLUMN_WRITERS = %w[update_column write_attribute].freeze

      # Methods that write multiple columns via keyword arguments.
      MULTI_COLUMN_WRITERS = %w[update_columns assign_attributes].freeze

      # Async enqueue methods that indicate a job is being dispatched.
      ASYNC_METHODS = ReferencePatterns::ENQUEUE_METHODS

      # Values of +analysis_status+. An empty +side_effects+ with ANALYZED
      # means no effects were found; the other two mean none were looked for.
      ANALYZED = 'analyzed'
      # No method definition to read: a proc, a lambda, a method the source
      # does not define, or one the source defines more than once on the line
      # Ruby reports when nothing tells which of those definitions ran.
      UNSUPPORTED = 'unsupported'
      # The method was found but its text could not be read.
      SOURCE_UNAVAILABLE = 'source_unavailable'

      # Assignment to a column through +self+: plain, conditional (`||=`,
      # `&&=`), or arithmetic (`+=`, `-=`, `*=`, `/=`). `self.token ||=
      # SecureRandom.uuid` in a before_create is arguably the most common
      # callback body in Rails and reported no write at all (EXTA-6). The
      # lookahead rejects `==` (comparison) and `=~` (regex match), the
      # latter having been read as a write. The word and the space after it
      # are possessive: neither can end anywhere but where it does.
      SELF_ASSIGNMENT_PATTERN = %r{self\.(\w++)\s*+(?:\|\||&&|[+\-*/])?=(?!=|~)}

      # Pre-compiled regex patterns (avoid dynamic regex construction in hot
      # loops). One whitespace run per side of the optional paren:
      # `\s*\(?\s*` let both runs split the same spaces, quadratic without
      # the Ruby 3.2+ match cache.
      SINGLE_COLUMN_WRITER_PATTERNS = SINGLE_COLUMN_WRITERS.to_h do |w|
        [w, /\b#{Regexp.escape(w)}\s*+(?:\(\s*+)?[:'"](\w+)/]
      end.freeze

      MULTI_COLUMN_WRITER_PATTERNS = MULTI_COLUMN_WRITERS.to_h do |w|
        [w, /\b#{Regexp.escape(w)}\s*+\(([^)]++)\)/m]
      end.freeze

      # A `name:` key inside a multi-column writer's argument list.
      KEYWORD_PATTERN = /\b(\w++)\s*+:(?!:)/

      DB_READ_PATTERNS = DB_READ_METHODS.to_h do |m|
        [m, /\.#{Regexp.escape(m)}\b/]
      end.freeze

      # @param source_code [String] Composite model source (with inlined concerns)
      # @param column_names [Array<String>] Model's database column names
      # @param segments [Array<Hash>, nil] where each part of +source_code+
      #   came from, as `{ start:, length:, file:, path: }` with 1-based lines,
      #   a file relative to the application root (nil outside it) and the
      #   absolute +path+ it was read from. With segments, operation lines are
      #   reported in their own file; without, they stay lines of +source_code+.
      # @param model [Class, nil] the class the callbacks run on. Given with
      #   segments, {#analyze} reads the body Ruby dispatches (see
      #   {#dispatched_nodes}); without, the first definition of the name.
      # @return [Ast::Node, nil] the parsed source, nil when it does not parse
      def parsed_root
        return @parsed_root if defined?(@parsed_root)

        @parsed_root = @per_segment ? nil : safe_parse(@source_code)
      end

      # Node types of a call to the same method in the next ancestor:
      # +super(...)+ and bare +super+ (Prism), +zsuper+ (the parser gem).
      SUPER_CALLS = %i[super forwarding_super zsuper].freeze

      # Node types whose children are statements run one after another.
      STATEMENT_LISTS = %i[program begin class module].freeze

      def initialize(source_code: nil, column_names: [], segments: nil, model: nil)
        @source_code = source_code
        @segments = segments
        @model = model
        @column_names = column_names.map(&:to_s)
        @parser = Ast::Parser.new
        @use_prism = @parser.prism_available?
        @operation_extractor = FlowAnalysis::OperationExtractor.new
        @per_segment = @source_code.nil? && @model && @segments&.all? { |part| part[:source].is_a?(String) }
        @segment_roots = {}.compare_by_identity
        @def_indexes = {}.compare_by_identity
        @lexical_scopes_cache = {}.compare_by_identity
        @line_starts_cache = {}.compare_by_identity
      end

      # Analyze a single callback and enrich it with side-effect data.
      #
      # Finds the callback's method body in the source, scans it for
      # side effects, and returns the original callback hash with an
      # added :side_effects key and an :analysis_status of ANALYZED,
      # UNSUPPORTED or SOURCE_UNAVAILABLE.
      #
      # With a model, the bodies read are the ones Ruby runs: the method the
      # model dispatches to, then each body a +super+ in it reaches. Their
      # effects are merged, operations in that order. When any of those
      # bodies has no definition in the source, the callback is UNSUPPORTED.
      #
      # @param callback_hash [Hash] Callback metadata from ModelExtractor:
      #   { type:, filter:, origin:, kind:, conditions: }. +origin+ (who
      #   wrote the callback) is kept as given; +analysis_status+ says only
      #   whether its body could be read.
      # @return [Hash] The callback hash with added :side_effects and
      #   :analysis_status keys
      def analyze(callback_hash)
        filter = callback_hash[:filter].to_s
        entries = if @model && @segments
                    dispatched_entries(filter)
                  else
                    node = find_method_node(filter)
                    node ? [[node, nil]] : []
                  end

        return unanalyzed(callback_hash, UNSUPPORTED) if entries.empty?

        bodies = entries.map do |node, segment|
          source = segment ? segment[:source] : @source_code
          raw = source.equal?(@source_code) ? method_source_from_node(node) : method_source_from_node(node, source)
          [node, scannable_source(raw), segment]
        end
        return unanalyzed(callback_hash, SOURCE_UNAVAILABLE) if bodies.any? { |_, scanned, _| scanned.nil? }

        callback_hash.merge(analysis_status: ANALYZED, side_effects: merged_side_effects(bodies))
      end

      # Side effects of one method definition, for a caller that already
      # holds its node (two methods can share a name, so a filter cannot
      # tell them apart).
      #
      # Unlike {#analyze}, service and mailer names are resolved in the
      # method's lexical scope, as job names are, so each entry agrees with
      # the unit's own edge to that class.
      #
      # @param method_node [Ast::Node] a :def or :defs node of {#parsed_root}
      # @return [Hash, nil] `{ columns_written:, jobs_enqueued:,
      #   services_called:, mailers_triggered:, source: }` where +source+ is
      #   the neutralized method text the scans ran over; nil when the method
      #   has no readable source
      def method_effects(method_node)
        method_source = method_scan_source(method_node)
        return nil if method_source.nil?

        nesting = nesting_for(method_node)
        {
          columns_written: detect_columns_written(method_source),
          jobs_enqueued: detect_jobs_enqueued(method_source, nesting),
          services_called: detect_services_called(method_source, nesting),
          mailers_triggered: detect_mailers_triggered(method_source, nesting),
          source: method_source
        }
      end

      private

      # Parse source code safely, returning nil on failure. Source nested
      # deeper than the stack can follow (a constant path thousands of
      # segments long) counts as a failure, not a crash.
      #
      # @param source [String, nil]
      # @return [Ast::Node, nil]
      def safe_parse(source = @source_code)
        return nil unless source.is_a?(String)

        @parser.parse(source)
      rescue StandardError, SystemStackError
        nil
      end

      # @param segment [Hash]
      # @return [Prism::Node, Ast::Node, nil]
      def segment_root(segment)
        return @segment_roots[segment] if @segment_roots.key?(segment)

        @segment_roots[segment] = parse_analysis_root(segment[:source])
      end

      def analysis_root
        return @analysis_root if defined?(@analysis_root)

        @analysis_root = @per_segment ? nil : parse_analysis_root(@source_code)
      end

      # Parse directly with Prism when available (WDS-98), avoiding whole-file
      # Ast::Node wrapper allocation. Falls back to Ast::Parser otherwise.
      def parse_analysis_root(source)
        return nil unless source.is_a?(String)
        return safe_parse(source) unless @use_prism

        result = Woods::ParseCache.parse(source)
        result.success? ? result.value : nil
      rescue StandardError, SystemStackError
        nil
      end

      # Index every instance-method `def` in +root+ once per distinct source,
      # shared across models via {Woods::ParseCache} and memoized per analyzer.
      #
      # @param source [String]
      # @param root [Prism::Node, Ast::Node, nil]
      # @return [Hash, nil]
      def def_index_for(source, root)
        return nil unless root && source

        @def_indexes[source] ||= if prism_node?(root)
                                   index_prism_defs(source, root)
                                 else
                                   index_ast_defs(source, root)
                                 end
      end

      def index_prism_defs(source, root)
        Woods::ParseCache.derive(:callback_prism_defs, source) do
          by_line = Hash.new { |hash, key| hash[key] = [] }
          by_name = {}
          parents = {}.compare_by_identity
          stack = [[root, nil]]
          while (frame = stack.pop)
            node, parent = frame
            if node.is_a?(Prism::DefNode) && node.receiver.nil?
              name = node.name.to_s
              by_line[[node.location.start_line, name]] << node
              by_name[name] ||= node
              parents[node] = parent
            end
            children = node.compact_child_nodes
            idx = children.length - 1
            while idx >= 0
              stack << [children[idx], node]
              idx -= 1
            end
          end
          { by_line: by_line, by_name: by_name, parents: parents }
        end
      end

      def index_ast_defs(source, root)
        Woods::ParseCache.derive(:callback_defs, source) do
          by_line = Hash.new { |hash, key| hash[key] = [] }
          by_name = {}
          root.find_all(:def).each do |node|
            by_line[[node.line, node.method_name]] << node
            by_name[node.method_name] ||= node
          end
          { by_line: by_line, by_name: by_name }
        end
      end

      def prism_node?(node)
        @use_prism && defined?(Prism::Node) && node.is_a?(Prism::Node)
      end

      # Find a method definition node by name in the cached AST.
      #
      # @param method_name [String]
      # @return [Prism::Node, Ast::Node, nil]
      def find_method_node(method_name)
        root = analysis_root
        return nil unless root
        return nil if method_name.empty? || !valid_method_name?(method_name)

        def_index_for(@source_code, root)&.dig(:by_name, method_name)
      end

      # The definitions Ruby runs for +method_name+ on the model: the one it
      # dispatches to, then each one a +super+ in the previous reaches.
      # Each is paired with its segment in per-segment mode (nil in composite
      # mode). Nothing is called.
      #
      # @param method_name [String]
      # @return [Array<Array(Prism::Node|Ast::Node, Hash|nil)>] in dispatch order;
      #   empty when a body cannot be placed in the source
      def dispatched_entries(method_name)
        return [] unless (@per_segment || analysis_root) && valid_method_name?(method_name)

        entries = []
        seen_nodes = []
        method = @model.instance_method(method_name)
        while method
          node, segment = dispatched_entry(method)
          return [] if node.nil? || seen_nodes.include?(node)

          seen_nodes << node
          entries << [node, segment]
          method = calls_super?(node) ? method.super_method : nil
        end
        entries
      rescue NameError
        []
      end

      # @param method [UnboundMethod]
      # @return [Array(Prism::Node|Ast::Node, Hash|nil), nil] the definition of
      #   +method+ and its segment (nil in composite mode), or nil when unresolvable
      def dispatched_entry(method)
        if @per_segment
          segment, line = segment_for_location(*method.source_location)
          return nil unless segment

          root = segment_root(segment)
          return nil unless root

          node = resolve_dispatched_node(method, line: line, source: segment[:source], root: root)
          node ? [node, segment] : nil
        else
          line = composite_line(*method.source_location)
          return nil unless line

          node = resolve_dispatched_node(method, line: line, source: @source_code, root: analysis_root)
          node ? [node, nil] : nil
        end
      end

      def resolve_dispatched_node(method, line:, source:, root:)
        name = method.original_name.to_s
        index = def_index_for(source, root)
        candidates = index&.dig(:by_line, [line, name]) || []
        return nil if candidates.empty?

        compiled = compiled_body(method)
        return nil if compiled && !compiled[:def]
        if compiled && candidates.all? { |node| node_start_byte(node) }
          return candidates.find { |node| line_column(node, source: source) == compiled[:column] }
        end
        return candidates.first if candidates.one?

        owned = candidates.select { |node| nesting_for(node, source: source).first == method.owner.name }
        owned.last if owned.one? || one_statement_list?(owned, root: root, parents: index[:parents])
      end

      # How Ruby compiled +method+, read from its instruction sequence.
      #
      # @param method [UnboundMethod]
      # @return [Hash, nil] `{ def: true, column: }` with the byte column, of
      #   the line its source location names, at which the compiled +def+
      #   starts; `{ def: false }` for a body no +def+ compiled (the block of
      #   a +define_method+); nil on a runtime that does not say
      def compiled_body(method)
        return nil unless defined?(RubyVM::InstructionSequence) && RubyVM::InstructionSequence.respond_to?(:of)

        compiled = RubyVM::InstructionSequence.of(method)&.to_a
        return nil unless compiled.is_a?(Array) && compiled[4].is_a?(Hash)
        return { def: false } unless compiled[9] == :method

        location = compiled[4][:code_location]
        { def: true, column: location[1] } if location.is_a?(Array) && location[0] == method.source_location&.last
      rescue StandardError
        nil
      end

      # @param node [Prism::Node, Ast::Node] a definition with a start byte
      # @param source [String]
      # @return [Integer] the byte column of its line at which it starts
      def line_column(node, source: @source_code)
        node_start_byte(node) - line_starts(source)[node_start_line(node) - 1]
      end

      def node_start_byte(node)
        prism_node?(node) ? node.location.start_offset : node.start_byte
      end

      def node_start_line(node)
        prism_node?(node) ? node.location.start_line : node.line
      end

      # @param nodes [Array<Prism::Node|Ast::Node>]
      # @param root [Prism::Node, Ast::Node]
      # @param parents [Hash, nil] Prism parent map from {#index_prism_defs}
      # @return [Boolean] true when every node is a statement of one list,
      #   so each runs, and the later replaces the earlier
      def one_statement_list?(nodes, root: analysis_root, parents: nil)
        if parents
          list = parents[nodes.first]
          return list.is_a?(Prism::StatementsNode) && nodes.all? { |node| parents[node].equal?(list) }
        end

        ast_parents = nodes.map { |node| parent_of(node, root: root) }
        list = ast_parents.first
        !list.nil? && STATEMENT_LISTS.include?(list.type) && ast_parents.all? { |parent| parent.equal?(list) }
      end

      # @param target [Ast::Node] a node of +root+
      # @param root [Ast::Node]
      # @return [Ast::Node, nil] the node holding +target+ as a child
      def parent_of(target, root: @parsed_root)
        pending = [root]
        while (node = pending.pop)
          children = Array(node.children).grep(Ast::Node)
          return node if children.any? { |child| child.equal?(target) }

          pending.concat(children)
        end
        nil
      end

      # @param path [String, nil] an absolute source path
      # @param line [Integer, nil] a line of that file
      # @return [Array(Hash, Integer), nil] the matching segment and line
      def segment_for_location(path, line)
        return nil unless path && line

        segment = @segments.find { |part| part[:path] && same_file?(part[:path], path) && line <= part[:length] }
        segment && [segment, line]
      end

      # @param path [String, nil] an absolute source path
      # @param line [Integer, nil] a line of that file
      # @return [Integer, nil] the line of the analysis source it maps to
      def composite_line(path, line)
        return nil unless path && line

        segment = @segments.find { |part| part[:path] && same_file?(part[:path], path) && line <= part[:length] }
        segment && (segment[:start] + line - 1)
      end

      # @return [Boolean] true when both paths name one file
      def same_file?(one, other)
        return true if File.expand_path(one) == File.expand_path(other)

        File.basename(one) == File.basename(other) && File.realpath(one) == File.realpath(other)
      rescue SystemCallError
        false
      end

      # Whether a method body calls +super+, outside definitions nested in
      # it (which do not run with it).
      #
      # @param node [Prism::Node, Ast::Node]
      # @return [Boolean]
      def calls_super?(node)
        return prism_calls_super?(node) if prism_node?(node)

        pending = Array(node.children).dup
        while (child = pending.pop)
          next unless child.is_a?(Ast::Node)
          return true if SUPER_CALLS.include?(child.type)

          pending.concat(Array(child.children)) unless %i[def defs].include?(child.type)
        end
        false
      end

      def prism_calls_super?(def_node)
        pending = def_node.compact_child_nodes.dup
        while (child = pending.pop)
          return true if child.is_a?(Prism::SuperNode) || child.is_a?(Prism::ForwardingSuperNode)
          next if child.is_a?(Prism::DefNode)

          pending.concat(child.compact_child_nodes)
        end
        false
      end

      # Side effects of each body Ruby runs, merged: names as a sorted set,
      # database reads in {DB_READ_METHODS} order, operations body by body.
      #
      # @param bodies [Array<Array(Ast::Node, String, Hash|nil)>] each node,
      #   its scannable source, and its segment in per-segment mode
      # @return [Hash]
      def merged_side_effects(bodies)
        effects = bodies.map do |node, source, segment|
          nesting = nesting_for(node, source: segment ? segment[:source] : @source_code)
          {
            columns_written: detect_columns_written(source),
            jobs_enqueued: detect_jobs_enqueued(source, nesting),
            services_called: detect_services_called(source, nesting),
            mailers_triggered: detect_mailers_triggered(source, nesting),
            database_reads: detect_database_reads(source),
            operations: extract_operations(node, segment: segment)
          }
        end
        return effects.first if effects.one?

        merged = %i[columns_written jobs_enqueued services_called mailers_triggered].to_h do |key|
          [key, effects.flat_map { |effect| effect[key] }.uniq.sort]
        end
        merged.merge(database_reads: DB_READ_METHODS & effects.flat_map { |effect| effect[:database_reads] },
                     operations: effects.flat_map { |effect| effect[:operations] })
      end

      # Extract the raw source text of a method from its AST node.
      #
      # @param node [Prism::Node, Ast::Node]
      # @param source [String]
      # @return [String, nil]
      def method_source_from_node(node, source = @source_code)
        if prism_node?(node)
          loc = node.location
          return source.byteslice(loc.start_offset, loc.length)
        end

        return source.byteslice(node.start_byte, node.end_byte - node.start_byte) if node.start_byte && node.end_byte

        return node.source if node.source

        return nil unless node.line && node.end_line

        lines = source.lines
        start_idx = node.line - 1
        end_idx = node.end_line - 1
        return nil if start_idx.negative? || end_idx >= lines.length

        lines[start_idx..end_idx].join
      end

      # A nested definition installs a method; its body does not run with
      # the enclosing method. Blank only those byte ranges, preserving
      # newlines and all surrounding executable source.
      def method_scan_source(node)
        source = method_source_from_node(node)
        return nil unless source

        if node.start_byte
          ranges = []
          pending = Array(node.children).dup
          while (child = pending.pop)
            next unless child.is_a?(Ast::Node)

            if %i[def defs].include?(child.type)
              first = child.start_byte && (child.start_byte - node.start_byte)
              last = child.end_byte && (child.end_byte - node.start_byte)
              next unless first && last && first >= 0 && last <= source.bytesize

              ranges << [first, last]
            else
              pending.concat(Array(child.children))
            end
          end
          cursor = 0
          pieces = ranges.sort.flat_map do |first, last|
            prefix = source.byteslice(cursor, first - cursor)
            blank = source.byteslice(first, last - first).b.gsub(/[^\n]/, ' ').force_encoding(source.encoding)
            cursor = last
            [prefix, blank]
          end
          source = (pieces << source.byteslice(cursor..-1)).join
        end
        scannable_source(source)
      end

      # Neutralize a method body before the regex scans run over it.
      #
      # The body is located by AST but scanned by regex, so
      # `logger.info "self.status = pending"` and a commented-out
      # `# self.status = 'x'` both reported a column write (EXTA-8).
      # {LineNeutralizer} blanks comment and string-literal bodies, which is
      # exactly the text a side-effect scan must not believe; identifiers,
      # call chains, and symbols — everything the patterns actually match —
      # survive untouched.
      #
      # @param method_source [String, nil]
      # @return [String, nil]
      def scannable_source(method_source)
        return nil if method_source.nil?

        LineNeutralizer.neutralize_lines(method_source).join
      end

      # Check if a filter string looks like a valid Ruby method name.
      # Rejects proc/lambda string representations and other non-method filters.
      #
      # @param name [String]
      # @return [Boolean]
      def valid_method_name?(name)
        name.match?(/\A[a-z_]\w*[!?=]?\z/i)
      end

      # Detect columns written by the callback method.
      #
      # Scans for self.col= assignments, update_column, update_columns,
      # write_attribute, and assign_attributes calls, cross-referencing
      # against the model's known column_names.
      #
      # @param method_source [String]
      # @return [Array<String>]
      def detect_columns_written(method_source)
        columns = Set.new

        # Pattern: self.col = value (plain, ||=, &&=, +=, … — never == or =~)
        method_source.scan(SELF_ASSIGNMENT_PATTERN).flatten.each do |col|
          columns << col if @column_names.include?(col)
        end

        # Pattern: update_column(:col, ...) / write_attribute(:col, ...)
        SINGLE_COLUMN_WRITER_PATTERNS.each_value do |pattern|
          method_source.scan(pattern).flatten.each do |col|
            columns << col if @column_names.include?(col)
          end
        end

        # Pattern: update_columns(col: ...) / assign_attributes(col: ...)
        closable = closable_source(method_source)
        MULTI_COLUMN_WRITER_PATTERNS.each_value do |pattern|
          closable.scan(pattern).each do |match|
            match[0].scan(KEYWORD_PATTERN).flatten.each do |col|
              columns << col if @column_names.include?(col)
            end
          end
        end

        columns.to_a.sort
      end

      # The source up to its last closing paren. An argument list can only
      # close there or earlier, and past it every unclosed `update_columns(`
      # would be read to the end of the method before failing: quadratic in
      # a body that repeats one.
      #
      # @param method_source [String]
      # @return [String]
      def closable_source(method_source)
        last = method_source.rindex(')')
        last ? method_source[0..last] : ''
      end

      # Detect jobs enqueued by the callback method.
      #
      # Matches Job/Worker classes calling async dispatch methods, named the
      # way Ruby resolves them inside the class that defines the method, so
      # an entry agrees with the model's enqueue edge.
      #
      # @param method_source [String]
      # @param nesting [Array<String>] scopes around the method, innermost first
      # @return [Array<String>]
      def detect_jobs_enqueued(method_source, nesting = [])
        ReferencePatterns.job_enqueues(method_source, enclosing: nesting).uniq.sort
      end

      # The class and module scopes open at the method's byte offset in
      # +source+, innermost first. A line can also contain the class
      # declaration, so its start is only a fallback.
      #
      # @param node [Prism::Node, Ast::Node] the method definition
      # @param source [String]
      # @return [Array<String>]
      def nesting_for(node, source: @source_code)
        offset = node_start_byte(node) || (node_start_line(node) && line_starts(source)[node_start_line(node) - 1])
        return [] unless offset

        scopes = lexical_scopes_for(source)
        scopes.select { |start, finish, _| start <= offset && offset < finish }.reverse.map(&:last)
      end

      def lexical_scopes_for(source)
        @lexical_scopes_cache[source] ||= Woods::ParseCache.derive(:lexical_scopes, source) do
          SourceNesting.lexical_scopes(source) || []
        end
      end

      # Byte offset at which each line of +source+ starts.
      #
      # @param source [String]
      # @return [Array<Integer>]
      def line_starts(source = @source_code)
        @line_starts_cache[source] ||= Woods::ParseCache.derive(:line_starts, source) do
          source.each_line.with_object([0]) do |text, starts|
            starts << (starts.last + text.bytesize)
          end
        end
      end

      # Detect service objects called by the callback method.
      #
      # Matches classes ending in Service followed by a method call,
      # namespace included (EXTA-2).
      #
      # @param method_source [String]
      # @param nesting [Array<String>] scopes around the method, innermost first
      # @return [Array<String>]
      def detect_services_called(method_source, nesting = [])
        ReferencePatterns.references(method_source, **ReferencePatterns::SERVICE_RULE, enclosing: nesting).uniq.sort
      end

      # Detect mailers triggered by the callback method.
      #
      # Matches classes ending in Mailer followed by a method call,
      # namespace included (EXTA-2).
      #
      # @param method_source [String]
      # @param nesting [Array<String>] scopes around the method, innermost first
      # @return [Array<String>]
      def detect_mailers_triggered(method_source, nesting = [])
        ReferencePatterns.references(method_source, **ReferencePatterns::MAILER_RULE, enclosing: nesting).uniq.sort
      end

      # Detect database read operations in the callback method.
      #
      # Checks for common ActiveRecord query methods called via dot notation.
      #
      # @param method_source [String]
      # @return [Array<String>]
      def detect_database_reads(method_source)
        DB_READ_PATTERNS.filter_map do |method, pattern|
          method if method_source.match?(pattern)
        end
      end

      # Extract operations using OperationExtractor from the method's AST node.
      # When +method_node+ is a direct Prism node (WDS-98), converts only that
      # single method subtree rather than the whole file.
      #
      # @param method_node [Prism::Node, Ast::Node, nil]
      # @param segment [Hash, nil] owning segment in per-segment mode
      # @return [Array<Hash>]
      def extract_operations(method_node, segment: nil)
        return [] unless method_node

        ast_node = if prism_node?(method_node)
                     @parser.convert_prism_subtree(method_node, segment ? segment[:source] : @source_code)
                   else
                     method_node
                   end
        operations = @operation_extractor.extract(ast_node)
        if segment
          file = segment[:file]
          return FlowAnalysis::OperationExtractor.relocate(operations) { |line| file ? [line, file] : [nil, nil] }
        end
        return operations unless @segments

        FlowAnalysis::OperationExtractor.relocate(operations) { |line| segment_location(line) }
      rescue StandardError, SystemStackError
        []
      end

      # @param line [Integer, nil] a line of the analysis source
      # @return [Array(Integer, String)] the line in, and the path of, the
      #   file that line came from; nils when that file is outside the
      #   application root or the line belongs to no segment
      def segment_location(line)
        segment = line && @segments.find { |part| line >= part[:start] && line < part[:start] + part[:length] }
        return [nil, nil] unless segment && segment[:file]

        [line - segment[:start] + 1, segment[:file]]
      end

      # The callback with empty side effects and the reason none were read.
      #
      # @param callback_hash [Hash]
      # @param status [String] UNSUPPORTED or SOURCE_UNAVAILABLE
      # @return [Hash]
      def unanalyzed(callback_hash, status)
        callback_hash.merge(analysis_status: status, side_effects: empty_side_effects)
      end

      # Return an empty side-effects structure.
      #
      # @return [Hash]
      def empty_side_effects
        {
          columns_written: [],
          jobs_enqueued: [],
          services_called: [],
          mailers_triggered: [],
          database_reads: [],
          operations: []
        }
      end
    end
  end
end
