# frozen_string_literal: true

require_relative '../../source_contributors'

module Woods
  module MCP
    module Renderers
      # Renders MCP tool responses as plain text with === dividers.
      # Lightweight fallback format with no markup.
      class PlainRenderer < ToolResponseRenderer
        DIVIDER = ('=' * 60).freeze

        # @param data [Hash] a {LookupMember.answer}
        # @return [String] plain text naming the member, its owner and its lines
        def render_lookup_member(data, indexed_ref: nil, **)
          owner = data['member_of'] || {}
          lines = ["#{data['identifier']} (member of #{owner['type']} #{owner['identifier']})", DIVIDER]
          lines << "Indexed ref: #{indexed_ref}" if indexed_ref
          lines << data['statement']
          location = member_location_lines(data)
          lines.push('', *location) unless location.empty?
          lines.push('', data['source_code'].chomp) if data['source_code']
          Array(data['candidates']).each_with_index do |candidate, index|
            lines.push('', "Candidate #{index + 1}: #{candidate_label(candidate, data)}",
                       *definition_location_lines(candidate, data))
            lines.push('', candidate['source_code'].chomp) if candidate['source_code']
          end
          lines.join("\n")
        end

        def render_lookup(data, indexed_ref: nil, **)
          return 'Unit not found' unless data.is_a?(Hash) && data['identifier']

          lines = []
          lines << "#{data['identifier']} (#{data['type']})"
          lines << DIVIDER
          lines << SourceContributors.label(data) if data['file_path']
          lines << "Namespace: #{data['namespace']}" if data['namespace']
          lines << "Indexed ref: #{indexed_ref}" if indexed_ref
          lines << ''

          if data['metadata'].is_a?(Hash) && !uninformative?(data['metadata'])
            lines << 'Metadata:'
            data['metadata'].each do |key, value|
              next if uninformative?(value)

              case value
              when Array
                items = value.reject { |item| uninformative?(item) }
                lines << "  #{key}:"
                items.each { |item| lines << "    - #{list_item(item)}" }
              when Hash
                pairs = value.reject { |_, v| uninformative?(v) }
                             .map { |k, v| "#{entry_label(data['metadata'], key, k)}=#{entry_value(v)}" }
                lines << "  #{key}: #{pairs.join(', ')}"
              else
                lines << "  #{key}: #{value}"
              end
            end
            lines << ''
          end

          if data['source_code']
            lines << 'Source:'
            lines << DIVIDER
            lines << data['source_code'].chomp
            lines << DIVIDER
            lines << ''
          end

          if data['dependencies'].is_a?(Array) && data['dependencies'].any?
            lines << "Dependencies: #{data['dependencies'].map { |dep| list_item(dep) }.join('; ')}"
          end

          if data['dependents'].is_a?(Array) && data['dependents'].any?
            lines << "Dependents: #{data['dependents'].map { |dep| list_item(dep) }.join('; ')}"
          end

          lines.join("\n").rstrip
        end

        def render_search(data, **)
          query = fetch_key(data, :query)
          count = fetch_key(data, :result_count, 0)
          results = fetch_key(data, :results, [])

          lines = []
          lines << "Search: \"#{query}\" (#{count} result#{'s' unless count == 1} returned)"
          lines << DIVIDER

          results.each do |r|
            ident = fetch_key(r, :identifier)
            type = fetch_key(r, :type)
            match = fetch_key(r, :match_field)
            line = "  #{ident} (#{type})"
            line += " - matched in #{match}" if match
            lines << line
          end

          note = fetch_key(data, :note)
          partial = fetch_key(data, :partial, false)
          lines << 'partial: true' if partial
          lines << "note: #{note}" if note
          lines.concat(search_completeness_lines(data))

          lines.join("\n").rstrip
        end

        def render_dependencies(data, **)
          render_plain_traversal('Dependencies', data)
        end

        def render_dependents(data, **)
          render_plain_traversal('Dependents', data)
        end

        # @param data [Hash] an answer of {PathTool.call}
        # @return [String] the answer in a sentence, then one numbered line per hop
        def render_path(data, **)
          lines = ["Path from #{data.dig(:from, :identifier)} to #{data.dig(:to, :identifier)}", DIVIDER,
                   PathTool.summary(data), PathTool.evidence_line(data)].compact
          lines << data[:hint] if data[:hint]
          data[:hops].each_with_index { |hop, index| lines << "  #{index + 1}. #{PathTool.hop_line(hop)}" }
          lines.concat(traversal_coverage_lines(data))
          lines.join("\n").rstrip
        end

        def render_structure(data, **)
          manifest = fetch_key(data, :manifest, {})
          lines = []
          lines << 'Codebase Structure'
          lines << DIVIDER

          %w[rails_version ruby_version git_branch git_sha extracted_at].each do |key|
            lines << "  #{key}: #{manifest[key]}" if manifest[key]
          end
          lines << "  units_indexed: #{manifest['total_units']}" if manifest['total_units']
          template_engines = fetch_key(data, :template_engines)
          if template_engines.is_a?(Array) && template_engines.any?
            lines << "  template_engines: #{template_engines.join(', ')}"
          end

          counts = manifest['counts']
          if counts.is_a?(Hash) && counts.any?
            lines << ''
            lines << 'Unit counts:'
            counts.sort_by { |_k, v| -v }.each { |type, count| lines << "  #{type}: #{count}" }
          end

          summary = fetch_key(data, :summary)
          if summary
            lines << ''
            lines << DIVIDER
            lines << summary
          end

          lines << ''
          lines << DIVIDER
          lines << 'Denominators:'
          lines << '  units_indexed     (manifest, structure): total ExtractedUnits written.'
          lines << '  graph_nodes       (pagerank, dependencies, dependents): units in the graph'
          lines << '                    (includes isolated units with no incoming/outgoing edges).'
          lines << '  searchable_entries (codebase_retrieve): retriever-store entries; semantic mode may include'
          lines << '                    per-chunk rows; lexical mode ranks published units. Store coverage varies.'

          lines.join("\n").rstrip
        end

        def render_graph_analysis(data, **)
          lines = []
          lines << 'Graph Analysis'
          lines << DIVIDER

          stats = fetch_key(data, :stats)
          if stats.is_a?(Hash)
            stats.each { |k, v| lines << "  #{k}: #{inline_value(v)}" }
            lines << ''
          end

          GRAPH_ANALYSIS_SECTIONS.each do |section|
            items = fetch_key(data, section)
            next unless items.is_a?(Array) && (items.any? || fetch_key(data, "#{section}_total"))

            lines << "#{section.tr('_', ' ').upcase}:"
            items.each do |item|
              lines << if item.is_a?(Hash) && item.key?('from')
                         "  #{plain_edge_line(item)}"
                       elsif item.is_a?(Hash) && item.key?('route')
                         "  #{item['route']} -> #{route_target(item)}"
                       elsif item.is_a?(Hash)
                         "  #{item['identifier']} (#{item['type']}) - #{item['dependent_count']} dependents"
                       else
                         "  #{inline_value(item)}"
                       end
            end

            total_key = "#{section}_total"
            offset = fetch_key(data, "#{section}_offset", 0)
            if fetch_key(data, total_key)
              position = offset.positive? ? " from offset #{offset}" : ''
              lines << "  (showing #{items.size} of #{fetch_key(data, total_key)}#{position}; truncated)"
            end
            lines << ''
          end

          lines.join("\n").rstrip
        end

        def render_domain_clusters(data, **)
          clusters = fetch_key(data, :clusters) || []
          total = fetch_key(data, :total) || clusters.size
          lines = ['Domain Clusters', DIVIDER, domain_page_line(data, clusters.size, total), '']

          clusters.each do |cluster|
            lines << "#{fetch_key(cluster, :name)} (#{fetch_key(cluster, :member_count, 0)} units)"
            hub = fetch_key(cluster, :hub)
            lines << "  hub: #{hub}" if hub
            types = fetch_key(cluster, :types)
            if types.is_a?(Hash) && types.any?
              lines << "  types: #{types.sort_by { |_, n| -n }.map { |type, n| "#{n} #{type}" }.join(', ')}"
            end
            entry_points = fetch_key(cluster, :entry_points) || []
            lines << "  entry points: #{entry_points.join(', ')}" if entry_points.any?
            omitted_entries = fetch_key(cluster, :entry_points_omitted, 0)
            lines << "  ... #{omitted_entries} more entry points not shown" if omitted_entries.positive?
            (fetch_key(cluster, :members) || []).each { |m| lines << "  #{m}" }
            omitted = fetch_key(cluster, :members_omitted, 0)
            lines << "  ... #{omitted} more members not shown" if omitted.positive?
            (fetch_key(cluster, :boundary_edges) || []).each do |edge|
              lines << "  boundary: #{fetch_key(edge, :from)} -> #{fetch_key(edge, :to)} (#{fetch_key(edge, :via)})"
            end
            omitted_edges = fetch_key(cluster, :boundary_edges_omitted, 0)
            lines << "  ... #{omitted_edges} more boundary connections not shown" if omitted_edges.positive?
            lines << ''
          end

          lines.concat(search_completeness_lines(data))
          lines.join("\n").rstrip
        end

        def render_pagerank(data, **)
          lines = []
          total = fetch_key(data, :total_nodes)
          filtered = fetch_key(data, :filtered_total)
          heading = if filtered.nil?
                      "PageRank Scores (ranking #{total} graph nodes)"
                    else
                      "PageRank Scores (ranking #{filtered} matching of #{total} graph nodes)"
                    end
          lines << heading
          lines << DIVIDER

          results = fetch_key(data, :results, [])
          results.each_with_index do |r, i|
            ident = fetch_key(r, :identifier)
            type = fetch_key(r, :type)
            score = fetch_key(r, :score)
            lines << "  #{i + 1}. #{ident} (#{type}) - #{score}"
          end

          lines.join("\n").rstrip
        end

        def render_framework(data, **)
          keyword = fetch_key(data, :keyword)
          count = fetch_key(data, :result_count, 0)
          results = fetch_key(data, :results, [])

          lines = []
          lines << "Framework: \"#{keyword}\" (#{count} results)"
          lines << DIVIDER

          results.each do |r|
            ident = fetch_key(r, :identifier)
            type = fetch_key(r, :type)
            lines << "  #{ident} (#{type})"
          end

          lines.join("\n").rstrip
        end

        def render_recent_changes(data, **)
          count = fetch_key(data, :result_count, 0)
          results = fetch_key(data, :results, [])

          lines = []
          lines << "Recent Changes (#{count} units)"
          lines << DIVIDER
          notice = fetch_key(data, :notice)
          lines << notice if notice

          results.each do |r|
            ident = fetch_key(r, :identifier)
            type = fetch_key(r, :type)
            modified = fetch_key(r, :last_modified) || '-'
            author = fetch_key(r, :author) || '-'
            lines << "  #{ident} (#{type}) - #{modified} - #{author}"
          end

          lines.join("\n").rstrip
        end

        def render_trace_flow(data, indexed_ref: nil, **)
          body = render_default(data)
          indexed_ref ? "Indexed ref: #{indexed_ref}\n#{body}" : body
        end

        # @param data [Object] Any data
        # @return [String] Plain text output
        def render_default(data)
          case data
          when Hash
            data.map { |k, v| "#{k}: #{inline_value(v)}" }.join("\n")
          when Array
            data.map { |item| "  #{inline_value(item)}" }.join("\n")
          else
            data.to_s
          end
        end

        private

        # One entry of a list in a lookup (a metadata list, dependencies,
        # dependents): a Hash as its informative `key: value` pairs, anything
        # else as text.
        #
        # An entry carrying file coordinates leads with its file lines (or
        # that they are not mapped) and its published-source lines, as the
        # Markdown renderer does.
        def list_item(item)
          return inline_value(item) unless item.is_a?(Hash)

          entry = item.transform_keys(&:to_s)
          shown = entry.reject { |_, v| uninformative?(v) }
          return shown.map { |k, v| "#{k}: #{entry_value(v)}" }.join(', ') unless entry.key?('file_line')

          pairs = shown.except(*COORDINATE_KEYS).map { |k, v| "#{k}: #{entry_value(v)}" }
          pairs.unshift(published_lines(entry)) if entry['line']
          pairs.unshift(file_lines(entry)).join(', ')
        end

        def entry_value(value)
          case value
          when Hash then "(#{list_item(value)})"
          when Array
            shown = value.reject { |item| uninformative?(item) }.map { |item| entry_value(item) }
            "[#{shown.join(', ')}]"
          else inline_value(value)
          end
        end

        # @param item [Hash] string-keyed edge-shaped report item
        # @return [String]
        def plain_edge_line(item)
          detail = item.except('from', 'to', 'via')
                       .map { |key, value| "#{key}: #{edge_value(value)}" }.join(', ')
          line = "#{edge_endpoint(item['from'])} -> #{edge_endpoint(item['to'])} (#{item['via']})"
          detail.empty? ? line : "#{line}: #{detail}"
        end

        # A nil endpoint (an ambiguous foreign-key owner, for example) prints
        # as a placeholder rather than an empty string.
        #
        # @param value [String, nil]
        # @return [String]
        def edge_endpoint(value)
          value.nil? ? '(unresolved)' : value
        end

        # @param value [Object] a detail hash value; arrays (e.g. `ambiguous_owners`) join
        #   as plain text instead of printing Ruby's `Array#inspect` syntax.
        # @return [Object]
        def edge_value(value)
          value.is_a?(Array) ? value.map { |item| inline_value(item) }.join(', ') : inline_value(value)
        end

        def render_plain_traversal(label, data)
          root = fetch_key(data, :root)
          found = fetch_key(data, :found)
          nodes = fetch_key(data, :nodes, {})
          message = fetch_key(data, :message)

          lines = []
          lines << "#{label} of #{root}"
          lines << DIVIDER

          if found == false
            lines << (message || "Identifier '#{root}' not found in the index.")
            return lines.join("\n").rstrip
          end

          lines.concat(traversal_coverage_lines(data))
          lines.concat(dependent_counts_lines(data))

          # Each row under a listed parent, not under the row printed before it (#1041).
          TraversalTree.rows(nodes).each do |row|
            info = row.info
            deps = fetch_key(info, :deps, [])
            # Set by the reader only in a graph spanning more than one database.
            database = fetch_key(info, :database)
            indent = '  ' * (row.level + 1)
            detached = " (depth #{TraversalTree.depth(info)})" if row.detached
            lines << "#{indent}#{row.id}#{" [#{database}]" if database}#{mapped_test_suffix(info)}#{detached}"
            deps.each { |d| lines << "#{indent}  -> #{d}" }
          end

          lines.concat(TraversalEvidenceText.lines(fetch_key(data, :explanation)))

          if fetch_key(data, :partial)
            lines << "Partial traversal (#{fetch_key(data, :partial_reason)}); " \
                     'narrow depth/types/via or increase max_nodes/max_edges.'
          end
          if (note = traversal_lower_bound_note(data, nodes.size))
            lines << note
          elsif fetch_key(data, :nodes_total)
            offset = fetch_key(data, :nodes_offset, 0)
            position = offset.positive? ? " from offset #{offset}" : ''
            lines << "  (showing #{nodes.size} of #{fetch_key(data, :nodes_total)}#{position}; truncated)"
          end

          lines.join("\n").rstrip
        end
      end
    end
  end
end
