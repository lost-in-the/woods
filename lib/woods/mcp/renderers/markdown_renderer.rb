# frozen_string_literal: true

require_relative '../../source_contributors'

module Woods
  module MCP
    module Renderers
      # Renders MCP tool responses as pure Markdown.
      # Headers, tables, code blocks, and bullet lists — no JSON structural markers.
      class MarkdownRenderer < ToolResponseRenderer
        # Coordinate keys {#metadata_item_summary} renders as labelled ranges.
        # ── lookup ──────────────────────────────────────────────────

        # @param data [Hash] a {LookupMember.answer}
        # @return [String] Markdown naming the member, its owner and its lines
        def render_lookup_member(data, indexed_ref: nil, **)
          owner = data['member_of'] || {}
          lines = ["## #{data['identifier']} (member of #{owner['type']} #{owner['identifier']})", '']
          lines << "**Indexed ref:** `#{indexed_ref}`" << '' if indexed_ref
          lines << data['statement']
          location = member_location_lines(data)
          lines.push('', *location.map { |line| "- #{line}" }) unless location.empty?
          lines.push('', '```ruby', data['source_code'].chomp, '```') if data['source_code']
          Array(data['candidates']).each_with_index do |candidate, index|
            lines.push('', "### Candidate #{index + 1}: #{candidate_label(candidate, data)}", '')
            definition_location_lines(candidate, data).each { |line| lines << "- #{line}" }
            lines.push('', '```ruby', candidate['source_code'].chomp, '```') if candidate['source_code']
          end
          lines.join("\n")
        end

        # @param data [Hash] Unit data from IndexReader#find_unit
        # @return [String] Markdown-formatted unit
        def render_lookup(data, indexed_ref: nil, **)
          return 'Unit not found' unless data.is_a?(Hash) && data['identifier']

          lines = []
          lines << "## #{data['identifier']} (#{data['type']})"
          lines << ''
          if SourceContributors.multiple?(data)
            lines << SourceContributors.label(data)
          elsif data['file_path']
            lines << "**File:** `#{data['file_path']}`"
          end
          lines << "**Namespace:** #{data['namespace']}" if data['namespace']
          lines << "**Indexed ref:** `#{indexed_ref}`" if indexed_ref
          lines << ''

          metadata = data['metadata']
          lines << render_metadata_section(metadata) if metadata.is_a?(Hash) && !uninformative?(metadata)

          if data['source_code']
            lines << '### Source'
            lines << ''
            lines << '```ruby'
            lines << data['source_code'].chomp
            lines << '```'
            lines << ''
          end

          if data['dependencies'].is_a?(Array) && data['dependencies'].any?
            lines << '### Dependencies'
            lines << ''
            data['dependencies'].each { |dep| lines << "- #{list_item(dep)}" }
            lines << ''
          end

          if data['dependents'].is_a?(Array) && data['dependents'].any?
            lines << '### Dependents'
            lines << ''
            data['dependents'].each { |dep| lines << "- #{list_item(dep)}" }
            lines << ''
          end

          lines.join("\n").rstrip
        end

        # ── search ──────────────────────────────────────────────────

        # @param data [Hash] Search results with :query, :result_count, :results
        # @return [String] Markdown search results
        def render_search(data, **)
          query = fetch_key(data, :query)
          count = fetch_key(data, :result_count, 0)
          results = fetch_key(data, :results, [])

          lines = []
          lines << "## Search: \"#{query}\""
          lines << ''
          lines << "#{count} result#{'s' unless count == 1} returned."
          lines << ''

          results.each do |r|
            ident = fetch_key(r, :identifier)
            type = fetch_key(r, :type)
            match = fetch_key(r, :match_field)
            line = "- **#{ident}** (#{type})"
            line += " — matched in #{match}" if match
            lines << line
          end

          note = fetch_key(data, :note)
          partial = fetch_key(data, :partial, false)
          if partial || note
            lines << ''
            lines << '**partial:** true' if partial
            lines << "**note:** #{note}" if note
          end

          lines.concat(search_completeness_lines(data))

          lines.join("\n").rstrip
        end

        # ── dependencies / dependents ───────────────────────────────

        # @param data [Hash] Traversal result with :root, :nodes, :found
        # @return [String] Markdown dependency tree
        def render_dependencies(data, **)
          render_traversal('Dependencies', data)
        end

        # @param data [Hash] Traversal result with :root, :nodes, :found
        # @return [String] Markdown dependents tree
        def render_dependents(data, **)
          render_traversal('Dependents', data)
        end

        # ── path ────────────────────────────────────────────────────

        # @param data [Hash] an answer of {PathTool.call}
        # @return [String] Markdown: the answer in a sentence, then one numbered line per hop
        def render_path(data, **)
          lines = ["## Path from #{data.dig(:from, :identifier)} to #{data.dig(:to, :identifier)}", '',
                   PathTool.summary(data), PathTool.evidence_line(data)].compact
          lines << data[:hint] if data[:hint]
          lines << '' if data[:hops].any?
          data[:hops].each_with_index { |hop, index| lines << "#{index + 1}. #{PathTool.hop_line(hop)}" }
          lines << ''
          lines.concat(traversal_coverage_lines(data))
          lines.join("\n").rstrip
        end

        # ── structure ───────────────────────────────────────────────

        # @param data [Hash] Structure data with :manifest and optional :summary
        # @return [String] Markdown structure overview
        def render_structure(data, **)
          manifest = fetch_key(data, :manifest, {})
          lines = []
          lines << '## Codebase Structure'
          lines << ''

          %w[rails_version ruby_version git_branch git_sha extracted_at].each do |key|
            lines << "- **#{key.tr('_', ' ').capitalize}:** #{manifest[key]}" if manifest[key]
          end
          lines << "- **Total units indexed:** #{manifest['total_units']}" if manifest['total_units']
          template_engines = fetch_key(data, :template_engines)
          if template_engines.is_a?(Array) && template_engines.any?
            lines << "- **Supported template engines:** #{template_engines.join(', ')}"
          end
          lines << ''

          counts = manifest['counts']
          if counts.is_a?(Hash) && counts.any?
            lines << '| Type | Count |'
            lines << '|------|-------|'
            counts.sort_by { |_k, v| -v }.each do |type, count|
              lines << "| #{type} | #{count} |"
            end
            lines << ''
          end

          summary = fetch_key(data, :summary)
          if summary
            lines << '### Summary'
            lines << ''
            lines << summary
            lines << ''
          end

          lines << structure_denominators_glossary
          lines.join("\n").rstrip
        end

        # Canonical glossary of the three index denominators that differ
        # across Woods' tools. Surfaced once in the structure tool so
        # readers don't have to cross-reference other tools' outputs to
        # understand why the numbers disagree. Resolves #105.
        def structure_denominators_glossary
          <<~GLOSSARY
            ### Denominators

            - **units_indexed** (manifest.json, `structure` tool) — total
              ExtractedUnits written by the extractor. Canonical count.
            - **graph_nodes** (`pagerank`, `dependencies`, `dependents`) —
              units present in the dependency graph, including isolated units
              with no incoming or outgoing edges.
            - **searchable_entries** (`codebase_retrieve`) — retriever-store
              entries. Semantic mode may include per-chunk rows; lexical mode
              ranks published units. Coverage depends on the configured store.
          GLOSSARY
        end

        # ── graph_analysis ──────────────────────────────────────────

        # @param data [Hash] Graph analysis with section arrays and stats
        # @return [String] Markdown graph analysis
        def render_graph_analysis(data, **)
          lines = []
          lines << '## Graph Analysis'
          lines << ''

          stats = fetch_key(data, :stats)
          if stats.is_a?(Hash)
            stats.each { |k, v| lines << "- **#{k}:** #{inline_value(v)}" }
            lines << ''
          end

          GRAPH_ANALYSIS_SECTIONS.each do |section|
            items = fetch_key(data, section)
            next unless items.is_a?(Array) && (items.any? || fetch_key(data, "#{section}_total"))

            lines << "### #{section.tr('_', ' ').capitalize}"
            lines << ''
            items.each do |item|
              lines << if item.is_a?(Hash) && item.key?('from')
                         graph_edge_line(item, bold: true)
                       elsif item.is_a?(Hash) && item.key?('route')
                         "- **#{item['route']}** -> #{route_target(item)}"
                       elsif item.is_a?(Hash) && item.key?('score')
                         "- **#{item['identifier']}** (#{item['type']}) — score: #{item['score']}"
                       elsif item.is_a?(Hash)
                         "- **#{item['identifier']}** (#{item['type']}) — #{item['dependent_count']} dependents"
                       else
                         "- #{inline_value(item)}"
                       end
            end

            total_key = "#{section}_total"
            if fetch_key(data, total_key)
              lines << ''
              offset = fetch_key(data, "#{section}_offset", 0)
              position = offset.positive? ? " from offset #{offset}" : ''
              lines << "_Showing #{items.size} of #{fetch_key(data, total_key)}#{position} (truncated)_"
            end
            lines << ''
          end

          lines.join("\n").rstrip
        end

        # ── domain_clusters ────────────────────────────────────────

        # @param data [Hash] Domain cluster data with :clusters and :total
        # @return [String] Markdown domain cluster overview
        def render_domain_clusters(data, **)
          clusters = fetch_key(data, :clusters) || []
          total = fetch_key(data, :total) || clusters.size
          lines = []
          lines << '## Domain Clusters'
          lines << ''
          lines << "#{total} domains detected."
          lines << domain_page_line(data, clusters.size, total)
          lines << ''

          clusters.each do |cluster|
            name = cluster[:name] || cluster['name']
            member_count = cluster[:member_count] || cluster['member_count'] || 0
            hub = cluster[:hub] || cluster['hub']
            lines << "### #{name} (#{member_count} units)"
            lines << ''
            lines << "**Hub:** #{hub}" if hub
            lines << ''

            # Type breakdown
            types = cluster[:types] || cluster['types']
            if types.is_a?(Hash) && types.any?
              type_parts = types.sort_by { |_, count| -count }.map { |type, count| "#{count} #{type}s" }
              lines << "**Types:** #{type_parts.join(', ')}"
            end

            # Entry points
            entry_points = cluster[:entry_points] || cluster['entry_points'] || []
            if entry_points.any?
              omitted = cluster[:entry_points_omitted] || cluster['entry_points_omitted'] || 0
              suffix = omitted.positive? ? ", _... #{omitted} more entry points not shown_" : ''
              lines << "**Entry points:** #{entry_points.join(', ')}#{suffix}"
            end

            members = cluster[:members] || cluster['members'] || []
            if members.any?
              lines << ''
              lines << '**Members:**'
              members.each { |m| lines << "- #{m}" }
              omitted = cluster[:members_omitted] || cluster['members_omitted'] || 0
              lines << "- _... #{omitted} more members not shown_" if omitted.positive?
            end

            boundaries = cluster[:boundary_edges] || cluster['boundary_edges'] || []
            if boundaries.any?
              lines << ''
              lines << '**Boundary connections:**'
              boundaries.each do |edge|
                from = edge[:from] || edge['from']
                to = edge[:to] || edge['to']
                via = edge[:via] || edge['via']
                lines << "- #{from} → #{to} (#{via})"
              end
              omitted = cluster[:boundary_edges_omitted] || cluster['boundary_edges_omitted'] || 0
              lines << "- _... #{omitted} more boundary connections not shown_" if omitted.positive?
            end

            lines << ''
          end

          lines.concat(search_completeness_lines(data))
          lines.join("\n").rstrip
        end

        # ── pagerank ────────────────────────────────────────────────

        # @param data [Hash] PageRank data with :total_nodes and :results
        # @return [String] Markdown table of ranked nodes
        def render_pagerank(data, **)
          lines = []
          lines << '## PageRank Scores'
          lines << ''
          total = fetch_key(data, :total_nodes)
          filtered = fetch_key(data, :filtered_total)
          lines << if filtered.nil?
                     "Ranking #{total} nodes in the dependency graph."
                   else
                     "Ranking #{filtered} matching nodes (of #{total} in the dependency graph)."
                   end
          lines << ''
          lines << '| Rank | Identifier | Type | Score |'
          lines << '|------|-----------|------|-------|'

          results = fetch_key(data, :results, [])
          results.each_with_index do |r, i|
            lines << "| #{i + 1} | #{fetch_key(r, :identifier)} | #{fetch_key(r, :type)} | #{fetch_key(r, :score)} |"
          end

          lines.join("\n").rstrip
        end

        # ── framework ───────────────────────────────────────────────

        # @param data [Hash] Framework search results
        # @return [String] Markdown framework results
        def render_framework(data, **)
          keyword = fetch_key(data, :keyword)
          count = fetch_key(data, :result_count, 0)
          results = fetch_key(data, :results, [])

          lines = []
          lines << "## Framework: \"#{keyword}\""
          lines << ''
          lines << "#{count} result#{'s' unless count == 1} found."
          lines << ''

          results.each do |r|
            ident = fetch_key(r, :identifier)
            type = fetch_key(r, :type)
            file = fetch_key(r, :file_path)
            line = "- **#{ident}** (#{type})"
            line += " — `#{file}`" if file
            lines << line
          end

          lines.join("\n").rstrip
        end

        # ── recent_changes ──────────────────────────────────────────

        # @param data [Hash] Recent changes with :result_count and :results
        # @return [String] Markdown table of recent changes
        def render_recent_changes(data, **)
          count = fetch_key(data, :result_count, 0)
          results = fetch_key(data, :results, [])

          lines = []
          lines << '## Recent Changes'
          lines << ''
          lines << "#{count} recently modified unit#{'s' unless count == 1}."
          lines << ''
          notice = fetch_key(data, :notice)
          lines.push(notice, '') if notice
          lines << '| Identifier | Type | Last Modified | Author |'
          lines << '|-----------|------|---------------|--------|'

          results.each do |r|
            ident = fetch_key(r, :identifier)
            type = fetch_key(r, :type)
            modified = fetch_key(r, :last_modified) || '-'
            author = fetch_key(r, :author) || '-'
            lines << "| #{ident} | #{type} | #{modified} | #{author} |"
          end

          lines.join("\n").rstrip
        end

        # ── trace_flow ──────────────────────────────────────────────

        # @param data [Hash] Serialized FlowDocument
        # @return [String] Markdown flow document with a step-by-step operations table
        def render_trace_flow(data, indexed_ref: nil, **)
          require_relative '../../flow_document'
          markdown = Woods::FlowDocument.from_h(data).to_markdown
          return markdown unless indexed_ref

          ref_line = "_Indexed ref: `#{indexed_ref}`_"
          header, rest = markdown.split("\n", 2)
          rest ? "#{header}\n\n#{ref_line}\n#{rest}" : "#{header}\n\n#{ref_line}"
        end

        # ── Default fallback ────────────────────────────────────────

        # @param data [Object] Any data
        # @return [String] Markdown-formatted default output
        def render_default(data)
          case data
          when Hash
            render_hash_as_markdown(data)
          when Array
            render_array_as_markdown(data)
          else
            data.to_s
          end
        end

        private

        # One line for an edge-shaped report item (from, to, via, then the
        # remaining keys in the order the report emits them).
        #
        # @param item [Hash] string-keyed
        # @param bold [Boolean] wrap the endpoints in ** for markdown
        # @return [String]
        def graph_edge_line(item, bold:)
          detail = item.except('from', 'to', 'via')
                       .map { |key, value| "#{key}: #{edge_value(value)}" }.join(', ')
          line = "#{edge_endpoint(item['from'], bold: bold)} -> #{edge_endpoint(item['to'], bold: bold)} " \
                 "(#{item['via']})"
          detail.empty? ? "- #{line}" : "- #{line}: #{detail}"
        end

        # A resolved endpoint is bolded (when markdown calls for it); a nil
        # endpoint (an ambiguous foreign-key owner, for example) is a plain
        # placeholder, never an empty bold pair (`****`).
        #
        # @param value [String, nil]
        # @param bold [Boolean]
        # @return [String]
        def edge_endpoint(value, bold:)
          return '(unresolved)' if value.nil?

          bold ? "**#{value}**" : value
        end

        # @param value [Object] a detail hash value; arrays (e.g. `ambiguous_owners`) join
        #   as plain text instead of printing Ruby's `Array#inspect` syntax.
        # @return [Object]
        def edge_value(value)
          value.is_a?(Array) ? value.map { |item| inline_value(item) }.join(', ') : inline_value(value)
        end

        def render_traversal(label, data)
          root = fetch_key(data, :root)
          found = fetch_key(data, :found)
          nodes = fetch_key(data, :nodes, {})
          message = fetch_key(data, :message)

          lines = []
          lines << "## #{label} of #{root}"
          lines << ''

          if found == false
            lines << (message || "Identifier '#{root}' not found in the index.")
            return lines.join("\n").rstrip
          end

          lines.concat(traversal_coverage_lines(data))
          lines.concat(dependent_counts_lines(data))

          # Each row under a listed parent, not under the row printed before it (#1041).
          TraversalTree.rows(nodes).each do |row|
            id = row.id
            info = row.info
            deps = fetch_key(info, :deps, [])
            # Present only where one identifier names units of several types,
            # so the reader is told rather than shown one of them silently.
            types = fetch_key(info, :types)
            # Likewise for the database: the reader sets it only in a graph
            # spanning more than one.
            database = fetch_key(info, :database)
            indent = '  ' * row.level
            suffix = types ? " (#{Array(types).join(', ')})" : ''
            suffix += " [#{database}]" if database
            suffix += mapped_test_suffix(info)
            suffix += " (depth #{TraversalTree.depth(info)})" if row.detached
            lines << "#{indent}- **#{id}**#{suffix}"
            deps.each { |d| lines << "#{indent}  - #{d}" }
          end

          lines.concat(TraversalEvidenceText.lines(fetch_key(data, :explanation)))

          if fetch_key(data, :partial)
            lines << "Partial traversal (#{fetch_key(data, :partial_reason)}); " \
                     'narrow depth/types/via or increase max_nodes/max_edges.'
          end
          if (note = traversal_lower_bound_note(data, nodes.size))
            lines << '' << "_#{note}_"
          elsif fetch_key(data, :nodes_total)
            lines << '' << truncation_note(data, nodes.size)
          end

          lines.join("\n").rstrip
        end

        # The line `graph_analysis` prints over a paged section, reused
        # verbatim for a paged traversal (B-183).
        #
        # @param data [Hash] the paged payload
        # @param shown [Integer] entries in the page
        # @return [String]
        def truncation_note(data, shown)
          offset = fetch_key(data, :nodes_offset, 0)
          position = offset.positive? ? " from offset #{offset}" : ''
          "_Showing #{shown} of #{fetch_key(data, :nodes_total)}#{position} (truncated)_"
        end

        def render_metadata_section(metadata)
          lines = []
          lines << '### Metadata'
          lines << ''

          metadata.each do |key, value|
            next if uninformative?(value)

            case value
            when Array
              items = value.reject { |item| uninformative?(item) }
              lines << "**#{key}:**"
              items.each { |item| lines << "  - #{list_item(item)}" }
            when Hash
              pairs = value.reject { |_, v| uninformative?(v) }
                           .map { |k, v| "#{entry_label(metadata, key, k)}=#{metadata_value(v)}" }
              lines << "**#{key}:** #{pairs.join(', ')}"
            else
              lines << "**#{key}:** #{value}"
            end
          end
          lines << ''
          lines.join("\n")
        end

        # One metadata entry as `key: value` pairs. An entry carrying file
        # coordinates leads with its file lines and labels the annotated
        # `line`/`end_line` as published-source lines, so a reader never
        # cites a published line as a file line. Nested hashes (a callback's
        # `declaration`) are summarized the same way.
        #
        # @param item [Hash]
        # @return [String]
        #
        # A value that says nothing is left out: nil, an empty string, an
        # empty list, an empty hash, and a nested hash with nothing but those
        # (a callback's six empty side-effect lists). On a large model those
        # were most of the metadata; an association line read
        # `through: , through_db: , polymorphic: ,`. `false` and `0` are
        # kept: they are answers.
        def metadata_item_summary(item)
          entry = item.transform_keys(&:to_s)
          shown = entry.reject { |_, value| uninformative?(value) }
          return shown.map { |k, v| "#{k}: #{metadata_value(v)}" }.join(', ') unless entry.key?('file_line')

          # A null file line is an answer ("not mapped"), so the coordinates
          # are read from the whole entry, not from what is left to show.
          pairs = shown.except(*COORDINATE_KEYS).map { |k, v| "#{k}: #{metadata_value(v)}" }
          pairs.unshift(published_lines(entry)) if entry['line']
          pairs.unshift(file_lines(entry))
          pairs.join(', ')
        end

        # One entry of a list in a lookup (a metadata list, dependencies,
        # dependents): a Hash as its `key: value` pairs, anything else as text.
        def list_item(item)
          item.is_a?(Hash) ? metadata_item_summary(item) : inline_value(item)
        end

        def metadata_value(value)
          case value
          when Hash then "(#{metadata_item_summary(value)})"
          when Array
            shown = value.reject { |item| uninformative?(item) }.map { |item| metadata_value(item) }
            "[#{shown.join(', ')}]"
          else inline_value(value)
          end
        end

        def render_hash_as_markdown(hash)
          lines = []
          hash.each do |key, value|
            case value
            when Hash
              lines << "**#{key}:**"
              value.each { |k, v| lines << "  - #{k}: #{inline_value(v)}" }
            when Array
              lines << "**#{key}:** #{value.size} items"
              value.first(10).each do |item|
                shown = item.is_a?(Hash) ? item.values.first(3).map { |v| inline_value(v) }.join(', ') : item
                shown = inline_value(shown)
                lines << "  - #{shown}"
              end
            else
              lines << "**#{key}:** #{value}"
            end
          end
          lines.join("\n")
        end

        def render_array_as_markdown(array)
          return '_(empty)_' if array.empty?

          if array.first.is_a?(Hash)
            keys = array.first.keys.first(5)
            lines = []
            lines << "| #{keys.join(' | ')} |"
            lines << "| #{keys.map { '---' }.join(' | ')} |"
            array.each do |row|
              lines << "| #{keys.map { |k| inline_value(row[k]) }.join(' | ')} |"
            end
            lines.join("\n")
          else
            array.map { |item| "- #{inline_value(item)}" }.join("\n")
          end
        end
      end
    end
  end
end
