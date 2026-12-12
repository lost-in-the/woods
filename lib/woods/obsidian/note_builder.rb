# frozen_string_literal: true

require 'set'
require 'yaml'
require 'woods/export/unit_facts'

module Woods
  module Obsidian
    # Renders one extracted unit into a single Obsidian note: flat YAML
    # frontmatter (the machine-queryable surface) followed by a Markdown body
    # with wikilinks (the human surface).
    #
    # Two invariants from the design:
    # - **Edges come from the graph, not the unit.** The authoritative "Depends
    #   on" / "Used by" sections are rendered from +depends_on+/+used_by+ passed
    #   in by the exporter (derived from the dependency graph). The "Associations"
    #   section is an explicit, human-only nicety read from unit metadata and is
    #   not part of the machine edge contract.
    # - **Frontmatter is flat.** Obsidian's Properties UI cannot represent nested
    #   objects, so only scalars and flat lists go in YAML; structured edges live
    #   in the +_woods/+ sidecar. Frontmatter is emitted via Psych so any
    #   identifier (quotes, colons, hashes, newlines) is escaped correctly.
    class NoteBuilder
      # Cap on how many "Used by" links a single note renders before summarizing,
      # so a hub with hundreds of dependents doesn't dominate the note or graph.
      USED_BY_DISPLAY_CAP = 50

      ASSOCIATION_ORDER = %w[belongs_to has_one has_many has_and_belongs_to_many].freeze

      # @param name_mapper [NameMapper] resolves ids to wikilinks/paths
      # @param nodes [Hash] note-key => graph node for edge-endpoint types
      # @param pagerank [Hash{String=>Float}] persisted pagerank scores
      # @param analysis [Hash, nil] parsed graph_analysis.json (hubs/cycles/orphans/bridges) or nil
      # @param include_source [Boolean] embed scrubbed source code
      # @param scanner [#scan, nil] credential scanner (required when include_source)
      # @param obsidian [Boolean] Obsidian flavor: wikilinks, tags and aliases in the
      #   frontmatter, and callouts. False renders plain Markdown with relative links.
      def initialize(name_mapper:, nodes:, pagerank: {}, analysis: nil, include_source: false, scanner: nil,
                     identifiers: {}, ambiguous_identifiers: Set.new, obsidian: true)
        @obsidian = obsidian
        @identifiers = identifiers
        @ambiguous_identifiers = ambiguous_identifiers
        @mapper = name_mapper
        @nodes = nodes || {}
        @pagerank = pagerank || {}
        @include_source = include_source
        @scanner = scanner
        @hubs = identifier_set(analysis, 'hubs')
        @bridges = identifier_set(analysis, 'bridges')
        @orphans = plain_set(analysis, 'orphans')
        @cycle_members = cycle_member_set(analysis)
      end

      # @param id [String, Array<String>] note key: bare id for standalone use, or [identifier, type]
      # @param unit [Hash] parsed unit JSON (used only for body facts)
      # @param depends_on [Array<Hash>] [{ target:, via: }] filtered to the emitted set
      # @param used_by [Array<String, Array<String>>] unique dependent note keys filtered to the emitted set
      # @return [String] the rendered note. A failed source scrub omits the source
      #   section (the note is still written); build never returns nil.
      def build(id:, unit:, depends_on:, used_by:)
        sections = [
          frontmatter(id, unit, depends_on, used_by),
          heading(id, unit),
          meta_line(unit),
          callout(id, used_by),
          depends_section(id, depends_on),
          used_by_section(id, used_by),
          associations_section(id, unit),
          schema_section(unit),
          source_section(unit)
        ].compact

        "#{sections.join("\n\n")}\n"
      end

      private

      # ── Frontmatter ──────────────────────────────────────────────────

      def frontmatter(id, unit, depends_on, used_by)
        fm = {
          'woods_managed' => true,
          'id' => @identifiers.fetch(id, id),
          'type' => unit['type'],
          'file' => unit['file_path'],
          'source_hash' => unit['source_hash'],
          'pagerank' => pagerank_for(id),
          'dependency_count' => depends_on.size,
          'dependent_count' => used_by.size,
          'tags' => (tags_for(id, unit) if @obsidian),
          'aliases' => ([@identifiers.fetch(id, id)] if @obsidian)
        }.compact
        "#{fm.to_yaml}---"
      end

      def analysis_identifier(id)
        identifier = @identifiers.fetch(id, id)
        identifier unless @ambiguous_identifiers.include?(identifier)
      end

      def pagerank_for(id)
        score = @pagerank[analysis_identifier(id)]
        score&.round(6)
      end

      def tags_for(id, unit)
        id = analysis_identifier(id)
        tags = ['woods/unit', "woods/#{unit['type']}"]
        tags << 'woods/hub' if @hubs.include?(id)
        tags << 'woods/orphan' if @orphans.include?(id)
        tags << 'woods/cycle' if @cycle_members.include?(id)
        tags << 'woods/bridge' if @bridges.include?(id)
        tags
      end

      # ── Body ─────────────────────────────────────────────────────────

      def heading(id, unit)
        "# #{unit['identifier'] || id}"
      end

      def meta_line(unit)
        meta = unit['metadata'] || {}
        parts = []
        parts << "**File:** `#{unit['file_path']}`" if unit['file_path']
        parts << "**LOC:** #{meta['loc']}" if meta['loc']
        parts << table_part(meta) if meta['table_name']
        parts.empty? ? nil : parts.join(' | ')
      end

      def table_part(meta)
        cols = meta['column_count'] || (meta['columns'] || []).size
        part = "**Table:** #{meta['table_name']}"
        part += " (#{cols} columns)" if cols.is_a?(Integer) && cols.positive?
        part
      end

      def callout(id, used_by)
        if @hubs.include?(analysis_identifier(id))
          pr = pagerank_for(id)
          suffix = pr ? " (PageRank #{format('%.4f', pr)})" : ''
          "> #{callout_title('Hub — high blast radius')}\n> #{used_by.size} units depend on this#{suffix}."
        elsif @cycle_members.include?(analysis_identifier(id))
          "> #{callout_title('Part of a dependency cycle')}\n> This unit participates in a circular dependency."
        end
      end

      def callout_title(title)
        @obsidian ? "[!warning] #{title}" : "**#{title}**"
      end

      def link(target, from)
        return @mapper.wikilink(target) if @obsidian

        @mapper.markdown_link(target, from: @mapper.path_for(from))
      end

      def link_for_identifier(identifier, from)
        return @mapper.wikilink_for_identifier(identifier) if @obsidian

        @mapper.markdown_link_for_identifier(identifier, from: @mapper.path_for(from))
      end

      def depends_section(id, depends_on)
        rows = depends_on.filter_map do |dep|
          target = dep[:target] || dep['target']
          via = dep[:via] || dep['via']
          member = dep[:target_member] || dep['target_member']
          link = link(target, id)
          next unless link

          member_label = format_target_member(member)
          [target.to_s, via.to_s, member_label.to_s, "- #{link}#{" — *#{via}*" if via}#{member_label}"]
        end
        return nil if rows.empty?

        lines = rows.sort_by { |target, via, member_label, _| [target, via, member_label] }.map(&:last)
        (['## Depends on'] + lines).join("\n")
      end

      def format_target_member(member)
        return nil unless member.is_a?(Hash)

        name = member[:name] || member['name']
        return nil unless name

        resolution = member[:resolution] || member['resolution']
        owner = member[:owner] || member['owner']
        details = [resolution, ("owner: #{owner}" if owner)].compact
        details.empty? ? " (`##{name}`)" : " (`##{name}`, #{details.join(', ')})"
      end

      def used_by_section(id, used_by)
        return nil if used_by.empty?

        shown = used_by.sort.first(USED_BY_DISPLAY_CAP)
        lines = ["## Used by (#{used_by.size})"]
        shown.group_by { |sid| @nodes.dig(sid, 'type') || 'other' }.sort.each do |type, sids|
          links = sids.sort.filter_map { |sid| link(sid, id) }
          lines << "**#{pluralize(type)}:** #{links.join(', ')}" unless links.empty?
        end
        more = used_by.size - shown.size
        lines << "*…and #{more} more (see graph)*" if more.positive?
        lines.join("\n")
      end

      def associations_section(id, unit)
        return nil unless unit['type'] == 'model'

        by_type = Woods::Export::UnitFacts.new(unit).associations_by_type
        return nil if by_type.empty?

        lines = ['## Associations']
        ASSOCIATION_ORDER.each do |macro|
          rendered = render_associations(id, by_type[macro])
          lines << "**#{macro}:** #{rendered.join(', ')}" unless rendered.empty?
        end
        lines.size > 1 ? lines.join("\n") : nil
      end

      # +items+ are UnitFacts association entries: { target:, dependent: }.
      def render_associations(id, items)
        return [] unless items

        items.filter_map do |assoc|
          link = link_for_identifier(assoc[:target], id)
          next unless link

          assoc[:dependent] ? "#{link} (dependent: #{assoc[:dependent]})" : link
        end.sort
      end

      # Human-readable schema highlights (model only) — enums, scopes, concerns,
      # callbacks — formatted from the shared UnitFacts.
      def schema_section(unit)
        return nil unless unit['type'] == 'model'

        highlights = Woods::Export::UnitFacts.new(unit).schema_highlights
        parts = []
        parts << "**Enums:** #{highlights[:enums].keys.sort.join(', ')}" if highlights[:enums].any?
        parts << "**Scopes:** #{highlights[:scopes].sort.join(', ')}" if highlights[:scopes].any?
        parts << "**Concerns:** #{highlights[:concerns].sort.join(', ')}" if highlights[:concerns].any?
        parts << "**Callbacks:** #{format_callbacks(highlights[:callbacks])}" if highlights[:callbacks].any?

        parts.empty? ? nil : (['## Schema'] + parts).join("\n")
      end

      def format_callbacks(callbacks)
        callbacks.map { |cb| [cb[:type], cb[:filter]].compact.join(' ') }.sort.join(', ')
      end

      # Renders the source block when enabled. If the credential scrub fails it
      # returns nil (omit the section) rather than shipping unscrubbed source —
      # the note is still written, just without its source block.
      def source_section(unit)
        return nil unless @include_source

        code = unit['source_code']
        return nil if code.nil? || code.to_s.empty?

        scrubbed = scrub(code)
        return nil if scrubbed.nil?

        "## Source\n\n```ruby\n#{scrubbed.chomp}\n```"
      end

      def scrub(code)
        return code unless @scanner

        scanned, = @scanner.scan(code)
        scanned
      rescue StandardError
        nil
      end

      # ── Analysis sets ────────────────────────────────────────────────

      def identifier_set(analysis, key)
        entries = analysis && analysis[key]
        return Set.new unless entries.is_a?(Array)

        entries.filter_map { |e| e.is_a?(Hash) ? e['identifier'] : e }.to_set
      end

      def plain_set(analysis, key)
        entries = analysis && analysis[key]
        entries.is_a?(Array) ? entries.to_set : Set.new
      end

      def cycle_member_set(analysis)
        cycles = analysis && analysis['cycles']
        return Set.new unless cycles.is_a?(Array)

        cycles.flatten.to_set
      end

      def pluralize(type)
        type.end_with?('y') ? "#{type[0..-2]}ies" : "#{type}s"
      end
    end
  end
end
