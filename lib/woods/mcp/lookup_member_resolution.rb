# frozen_string_literal: true

require 'prism'
require 'set'
require_relative '../method_table'
require_relative '../file_lines'
require_relative '../parse_cache'

module Woods
  module MCP
    module LookupMember
      # Which definition of a member its owner responds to, read in Ruby's
      # method resolution order as far as the published index records it.
      #
      # The order, nearest first, for each unit of the owner's superclass
      # chain (the owner, then the parent its `:inheritance` edge or
      # `parent_class` names, and so on):
      #
      # 1. modules the unit's own body prepends (`prepend P` read by a Prism
      #    walk), when P's source is inlined;
      # 2. the unit's own body: its `def`s and the class-body macros that
      #    define the name ({Macros}), the later line first;
      # 3. the concerns inlined at this level: the inlined concerns of the
      #    unit that its parent's unit does not also inline (Ruby skips a
      #    module a superclass already includes).
      #
      # Within one level, the order of the inlined concerns is Ruby's only
      # where the extractor writes them in `included_modules` order (a model,
      # nearest first). A controller's are sorted by name, so two of its
      # concerns that define the name are reported as candidates, not ranked.
      #
      # A call Woods does not know that may define the name is an answer
      # that says it cannot tell, not a step past that level.
      #
      # What the index cannot settle is stated as a caveat: a prepended
      # module whose source is not inlined, and a chain that stops at a parent
      # that is not a published unit when the answer is an inlined concern
      # of the last unit read.
      class Resolution
        # Superclass levels read at most (cycle-safe besides).
        MAX_DEPTH = 16

        # Parents that end an application chain: framework roots that hold no
        # application definition.
        FRAMEWORK_ROOTS = %w[Object BasicObject ActiveRecord::Base ActionController::Base ActionController::API
                             ActionController::Metal ActionMailer::Base ActiveJob::Base].freeze

        # Unit types whose inlined concern blocks are written in
        # `included_modules` order (ModelExtractor#extract_included_modules).
        # ControllerExtractor#detect_included_concerns sorts them by name.
        ORDERED_TYPES = %w[model].freeze

        # Unit types whose extractor inlines concerns, every concern of the
        # whole ancestry (`included_modules`). The level of an inlined concern
        # is read off which units of the chain inline it, so the walk from
        # such a unit continues only through units of these types.
        INLINING_TYPES = %w[model controller].freeze

        # One definition of the member. +unit+ is the published unit whose
        # source holds the entry's lines; +level+ indexes the superclass chain;
        # +origin+ is :own, :concern or :prepended, or :macro / :possible_macro
        # for a class-body call that defines the name / may define it.
        Candidate = Struct.new(:entry, :unit, :level, :origin, :concern, keyword_init: true)

        # Definitions of equal standing. An unordered group with several
        # candidates cannot be ranked; +extras+ are the definitions each
        # candidate's own body overrides.
        Group = Struct.new(:candidates, :ordered, :extras)

        # What Ruby can reach when every candidate of an open path is skipped:
        # +steps+ in MRO order up to any guaranteed fallback, and +closed+ when
        # a fallback guarantees the method is defined.
        Fallback = Struct.new(:steps, :closed, keyword_init: true) do
          def eligible_candidates
            steps.flat_map do |kind, payload, _|
              case kind
              when :definite, :conditional then [payload]
              when :unordered, :exhaustive then payload
              else []
              end
            end
          end
        end

        # @return [Array<Hash>] the owner's unit, then each superclass unit read
        attr_reader :chain
        # @return [Candidate, nil] the definition Ruby calls, when established
        attr_reader :chosen
        # @return [Array<Candidate>, nil] definitions the index cannot rank
        attr_reader :ambiguous
        # @return [Array<Candidate>] definitions the answer overrides
        attr_reader :overridden
        # @return [Array<String>] what the index could not establish
        attr_reader :caveats
        # @return [Symbol, nil] :paths when {#ambiguous} holds definitions of
        #   one body that a static reading cannot order ({Alternatives}),
        #   nil when it holds concerns whose include order is not published
        attr_reader :ambiguity
        # @return [Hash, nil] the extractor's runtime record of where Ruby
        #   defines the member (`action_sources`), when it picked {#chosen}
        #   among such definitions
        attr_reader :installed
        # @return [Candidate, nil] a call Woods does not know that names the
        #   member when nothing else on that side defines it (the answer is
        #   then not found)
        attr_reader :unresolved_macro

        # @return [String, nil] why the chain stopped at a parent its typed
        #   `:inheritance` edge names when only another type's unit is
        #   published under that identifier
        def mismatched_parent
          @stop_reason if @other_type
        end

        # @param unit [Hash] the owner's published unit
        # @param reference [Reference]
        # @param find_unit [#call, nil] (identifier, type) => published unit or nil
        def initialize(unit, reference, find_unit: nil)
          @unit = unit
          @reference = reference
          @find_unit = find_unit
          @caveats = []
          @overridden = []
        end

        # @return [Resolution, nil] nil when no definition was found
        def call
          read_chain
          groups = levels.flat_map(&:last) + @fallbacks
          index = groups.index { |group| group.candidates.any? }
          return nil unless index

          settled?(groups, index) ? self : nil
        end

        # @return [Integer] the chain level of the answer
        def level
          (chosen || ambiguous.first).level
        end

        private

        # @return [Boolean] false when the walk leaves no answer
        def settled?(groups, index)
          group = groups[index]
          later_groups = groups.drop(index + 1)
          later = flatten_groups(later_groups)
          alternatives = Alternatives.of(group.candidates)
          run = alternatives.take_while { |candidate| candidate.entry.key?(MethodTable::CANDIDATE) }
          covered = run.size > 1 && Exhaustive.call(run, @reference)
          alternatives = run if covered
          if !group.ordered && group.candidates.size > 1
            @ambiguous = group.candidates
            @overridden = definite(group.extras + later)
          elsif alternatives.size > 1
            rest_groups = remaining_groups(group.candidates.drop(alternatives.size) + group.extras, later_groups)
            settle_alternatives(alternatives, group.candidates + group.extras + later,
                                rest_groups: rest_groups, open: alternatives == run && !covered)
          else
            @chosen = group.candidates.first
            rest_in_group = group.candidates.drop(1) + group.extras
            rest = rest_in_group + later
            return answers_past_macro?(rest) if @chosen.origin == :possible_macro

            if @chosen.entry.key?(MethodTable::CANDIDATE)
              settle_conditional(@chosen, group.candidates + group.extras + later,
                                 remaining_groups(rest_in_group, later_groups))
            else
              @overridden = definite(rest)
            end
          end
          state_caveats
          true
        end

        # A call Woods does not know answers only in front of another
        # definition on that side, the one walking past it would answer
        # confidently; it then lists every definition past it, further calls
        # Woods does not know included. Alone, it leaves the member not found.
        def answers_past_macro?(rest)
          if definite(rest).empty?
            @unresolved_macro = @chosen
            @chosen = nil
            return false
          end
          @overridden = rest
          state_caveats
          true
        end

        def definite(candidates)
          candidates.reject { |candidate| candidate.origin == :possible_macro }
        end

        def flatten_groups(groups)
          groups.flat_map { |other| other.candidates + other.extras }
        end

        def remaining_groups(rest_in_group, later_groups)
          rest_in_group.empty? ? later_groups : [ordered_group(rest_in_group), *later_groups]
        end

        # Definitions of one body that no static reading orders are the
        # answer only where the extractor recorded the one Ruby defines;
        # otherwise each is a candidate, in source order. +open+ when Ruby
        # may run none of them.
        def settle_alternatives(alternatives, all, rest_groups:, open:)
          fallback, fallback_overridden = open ? collect_fallback(rest_groups) : [nil, nil]
          eligible = open ? alternatives + fallback.eligible_candidates : alternatives
          @installed, @chosen = Alternatives.installed(eligible, @unit, @reference)
          if @chosen
            @overridden = definite(all - [@chosen])
          else
            @ambiguity = :paths
            @ambiguous = alternatives.reverse # latest first, so now in source order
            if open
              @fallback = fallback
              @overridden = fallback_overridden
            else
              @overridden = definite(all - alternatives)
            end
          end
        end

        # A lone conditional definition can still be resolved by the runtime
        # action record (either itself or an eligible fallback); otherwise keep
        # it as the answer with its fallback chain.
        def settle_conditional(candidate, all, rest_groups)
          fallback, fallback_overridden = collect_fallback(rest_groups)
          @installed, matched = Alternatives.installed([candidate] + fallback.eligible_candidates, @unit, @reference)
          if matched
            @chosen = matched
            @overridden = definite(all - [@chosen])
          else
            @fallback = fallback
            @overridden = fallback_overridden
          end
        end

        # Walk remaining groups in MRO order past definitions Ruby may skip,
        # preserving unordered concern groups and continuing past conditional
        # fallbacks until a guaranteed definition closes the path.
        def collect_fallback(rest_groups)
          steps = []
          rest_groups.each_with_index do |group, group_index|
            next if group.candidates.empty?

            after_groups = rest_groups.drop(group_index + 1)
            if !group.ordered && group.candidates.size > 1
              step, closed, overridden = unordered_fallback(group, after_groups)
              steps << step
              return [Fallback.new(steps: steps, closed: true), overridden] if closed

              next
            end

            closed, overridden = ordered_fallback(group, after_groups, steps)
            return [Fallback.new(steps: steps, closed: true), overridden] if closed
          end
          [Fallback.new(steps: steps, closed: false), []]
        end

        def unordered_fallback(group, after_groups)
          if group.candidates.any? { |candidate| !candidate.entry.key?(MethodTable::CANDIDATE) }
            overridden = definite(group.extras + flatten_groups(after_groups))
            return [[:unordered, group.candidates, true], true, overridden]
          end

          all_group = group.candidates + group.extras
          closing = all_group.any? { |candidate| !candidate.entry.key?(MethodTable::CANDIDATE) }
          overridden = closing ? definite(flatten_groups(after_groups)) : []
          [[:unordered, all_group, closing], closing, overridden]
        end

        def ordered_fallback(group, after_groups, steps)
          candidates = group.candidates
          index = 0
          while index < candidates.size
            candidate = candidates[index]
            if candidate.origin == :possible_macro
              steps << [:macro, candidate, false]
              index += 1
            elsif candidate.entry.key?(MethodTable::CANDIDATE)
              run = candidates[index..].take_while { |entry| entry.entry.key?(MethodTable::CANDIDATE) }
              if run.size > 1 && Exhaustive.call(run, @reference)
                steps << [:exhaustive, run.reverse, true]
                rest_after = candidates.drop(index + run.size) + group.extras + flatten_groups(after_groups)
                return [true, definite(rest_after)]
              end
              run.each { |entry| steps << [:conditional, entry, false] }
              index += run.size
            else
              steps << [:definite, candidate, true]
              rest_after = candidates.drop(index + 1) + group.extras + flatten_groups(after_groups)
              return [true, definite(rest_after)]
            end
          end
          [false, []]
        end

        # [level, groups] for each unit of the chain, nearest first.
        def levels
          names = @chain.map { |unit| MethodTable.named_blocks(lines_of(unit)).map(&:last) }
          @unpublished_prepends = []
          @fallbacks = []
          @chain.each_with_index.map do |unit, level|
            here = level + 1 < @chain.size ? names[level] - names[level + 1] : names[level]
            prepended, unmatched = prepends(unit, here)
            @unpublished_prepends << [level, unit, unmatched] unless unmatched.empty?
            macros = macro_candidates(unit, level, written_name(unit))
            groups = prepended.map { |concern| ordered_group(concern_candidates(concern, level, :prepended)) }
            groups << ordered_group(own_candidates(unit, level, macros[:own]))
            groups << ordered_group(macros[:store])
            groups.concat(included_groups(here - prepended, level, names.first))
            groups << ordered_group(macros[:generated])
            @fallbacks << ordered_group(macros[:fallback])
            [level, groups]
          end
        end

        def ordered_group(candidates)
          Group.new(candidates, true, [])
        end

        def included_groups(concerns, level, order)
          concerns = concerns.sort_by { |concern| order.index(concern) || order.size }
          per_concern = concerns.map { |concern| concern_candidates(concern, level, :concern) }
          return per_concern.map { |candidates| ordered_group(candidates) } if ORDERED_TYPES.include?(@unit['type'])

          found = per_concern.reject(&:empty?)
          # One concern that defines the member has no include order to know.
          return [ordered_group(found.first)] if found.one?

          live, shadowed = partition_unordered_concerns(found)
          [Group.new(live, false, shadowed)]
        end

        def partition_unordered_concerns(found)
          live = []
          shadowed = []
          found.each do |candidates|
            chosen = live_in_concern(candidates)
            live.concat(chosen)
            shadowed.concat(candidates.drop(chosen.size))
          end
          [live, shadowed]
        end

        def live_in_concern(candidates)
          alternatives = Alternatives.of(candidates)
          return [candidates.first] if alternatives.empty?

          run = alternatives.take_while { |candidate| candidate.entry.key?(MethodTable::CANDIDATE) }
          run.size > 1 && Exhaustive.call(run, @reference) ? run : alternatives
        end

        # The unit's own definitions of the member, latest first: its `def`s
        # and the class-body macros that define the name (:macro) or may
        # (:possible_macro). Both define on the class itself, so the later
        # line is the one Ruby keeps.
        def own_candidates(unit, level, macros)
          name = written_name(unit)
          class_methods = ConcernClassMethods.own_lines(unit['source_code'], name)
          entries = LookupMember.methods_of(unit).select do |entry|
            entry['name'] == @reference.name && !entry['file_unit'] && entry['owner'] == name &&
              @reference.kind?(entry) && !class_methods.include?(entry['line'])
          end
          latest_first(candidates(entries, unit, level, :own, nil) + macros)
        end

        # +found+ by line, the later first. On one line a candidate comes
        # first: a definite definition replaces every earlier one of its
        # name and side, so one that survives beside a candidate precedes it.
        # Of two candidates that start on one line, the one ending later is
        # the later. Ties past that keep their order.
        def latest_first(found)
          found.each_with_index.sort_by do |candidate, index|
            entry = candidate.entry
            candidate_rank = entry.key?(MethodTable::CANDIDATE) ? [0, -entry['end_line'].to_i] : [1, 0]
            [-entry['line'].to_i, *candidate_rank, index]
          end.map(&:first)
        end

        # The class-body calls that define the member at this level, by
        # where Ruby ranks what they define ({Macros::RANKS}): :own with the
        # unit's own `def`s, :store after them, :generated after this level's
        # concerns, :fallback after every level of the chain.
        def macro_candidates(unit, level, name)
          found = { own: [], store: [], generated: [], fallback: [] }
          sites = Macros.sites(unit['source_code'], name, @reference)
          return found if sites.empty?

          metadata = unit['metadata'].is_a?(Hash) ? unit['metadata'] : {}
          locator = FileLines::Locator.new(unit['source_code'], metadata['source_line_map'])
          sites.each do |entry, known, rank|
            entry = with_aliased_visibility(unit, name, entry)
            found[rank] << Candidate.new(entry: locator.annotate(entry), unit: unit, level: level,
                                         origin: known ? :macro : :possible_macro, concern: nil)
          end
          found
        end

        # An alias takes the visibility of the method it copies: the latest
        # `def` of that name before it in the same body, when there is one.
        def with_aliased_visibility(unit, name, entry)
          return entry unless entry['alias_of'] && !entry.key?('visibility')

          earlier = LookupMember.methods_of(unit).select do |found|
            found['name'] == entry['alias_of'] && !found['file_unit'] && found['owner'] == name &&
              @reference.kind?(found) && found['line'] < entry['line']
          end
          aliased = earlier.max_by { |found| found['line'] }
          aliased ? entry.merge('visibility' => @reference.as_named(aliased)['visibility']) : entry
        end

        def written_name(unit)
          (@written_names ||= {})[unit['identifier']] ||= WrittenName.call(unit['source_code'], unit['identifier'])
        end

        # An inlined concern's definitions of the member, latest first, read
        # from the owner's own source where it inlines the concern.
        def concern_candidates(concern, level, origin)
          unit = blocks_of(@unit).include?(concern) ? @unit : @chain[level]
          class_methods = ConcernClassMethods.lines(unit['source_code'])
          entries = LookupMember.methods_of(unit).select do |entry|
            entry['name'] == @reference.name && entry['file_unit'] == concern && entry['owner'] == concern &&
              @reference.concern_kind?(entry, class_methods)
          end
          candidates(entries, unit, level, origin, concern)
        end

        def candidates(entries, unit, level, origin, concern)
          latest_first(entries.map do |entry|
            Candidate.new(entry: @reference.as_named(entry), unit: unit, level: level, origin: origin,
                          concern: concern)
          end)
        end

        def blocks_of(unit)
          (@blocks ||= {})[unit['identifier']] ||= MethodTable.named_blocks(lines_of(unit)).map(&:last)
        end

        def lines_of(unit)
          source = unit['source_code']
          source.is_a?(String) ? source.lines(chomp: true) : []
        end

        # The inlined concerns the unit's own body prepends, nearest first,
        # and the prepended constants whose source is not inlined at this level.
        # A written `prepend` of a concern first inlined at this level puts it
        # before the body. One a superclass already has is a no-op for an
        # `ActiveSupport::Concern` (`prepend_features` returns early) and is
        # prepended again for a plain module.
        def prepends(unit, here)
          known = blocks_of(unit)
          written = Mixins.calls(unit['source_code'], written_name(unit), :prepend)
          matched = written.map { |name, scopes| Mixins.resolve(name, scopes, known) }
          prepended = matched.compact.uniq.select { |concern| here.include?(concern) || !active_concern?(concern) }
          [prepended, written.reject.with_index { |_, index| matched[index] }.map(&:first)]
        end

        # Whether the inlined module's own body extends ActiveSupport::Concern.
        def active_concern?(concern)
          text = concern_sources.to_h[concern]
          Mixins.calls(text, concern, :extend).any? { |name, _| name.delete_prefix('::') == 'ActiveSupport::Concern' }
        end

        # Whether +concern+ is shown to be mixed in at a level Woods read: an
        # `include` or `prepend` of it written directly in the body of a unit
        # of the chain, or in the module body of an inlined concern that is
        # itself shown (an `ActiveSupport::Concern` dependency, or a module
        # including another). The written constant is resolved lexically
        # against the concerns the owner inlines ({Mixins.resolve}).
        def shown?(concern, seen = Set.new)
          return false unless seen.add?(concern)

          known = blocks_of(@unit)
          return true if @chain.any? { |unit| mixes_in?(unit['source_code'], written_name(unit), concern, known) }

          concern_sources.any? do |name, text|
            name != concern && mixes_in?(text, name, concern, known) && shown?(name, seen)
          end
        end

        def mixes_in?(source, identifier, concern, known)
          Mixins.calls(source, identifier, :include, :prepend).any? do |name, scopes|
            Mixins.resolve(name, scopes, known) == concern
          end
        end

        # [concern name, decoded source] of each block the owner inlines.
        def concern_sources
          @concern_sources ||= MethodTable.named_blocks(lines_of(@unit)).map { |_, text, name| [name, text] }
        end

        # The superclass chain, nearest first, as far as published units go.
        # @stop names the parent the walk did not read, or is :unrecorded
        # when the last unit names no parent; nil when the chain ends at a
        # framework root. @stop_reason says why the parent was not read.
        def read_chain
          @chain = [@unit]
          @stop = nil
          seen = Set[@unit['identifier']]
          loop do
            name, type, exact = parent_of(@chain.last)
            break @stop = :unrecorded unless name
            break if FRAMEWORK_ROOTS.include?(name)

            @stop_reason = unread_reason(name, seen)
            parent = @stop_reason ? nil : find_parent(name, type, exact)
            @stop_reason ||= parent_reason(name, parent, type)
            break @stop = name if @stop_reason

            @chain << parent
            seen << name
          end
        end

        def unread_reason(name, seen)
          return "the chain names #{name} twice" if seen.include?(name)

          "Woods reads at most #{MAX_DEPTH} superclasses" if @chain.size >= MAX_DEPTH
        end

        def parent_reason(name, parent, type)
          if @other_type
            return "its parent #{name} is not a published #{type} unit; the unit published as #{name} is a " \
                   "#{@other_type} unit"
          end
          return "its parent #{name} is not a published unit" unless parent
          return nil if comparable?(parent)

          "its parent #{name} is published as a #{parent['type']} unit, which does not inline its concerns"
        end

        def comparable?(parent)
          !INLINING_TYPES.include?(@unit['type']) || INLINING_TYPES.include?(parent['type'])
        end

        def find(name, type)
          return nil unless @find_unit

          @find_unit.call(name, type)
        end

        # The parent's published unit. An edge that names a type is read only
        # as a unit of that type: another type's unit under the same
        # identifier is not the parent (@other_type names it for the caveat).
        # A type guessed from the child (`parent_class`) is only preferred.
        def find_parent(name, type, exact)
          found = find(name, type)
          return found if found && (!exact || found['type'] == type)
          return find(name, nil) unless exact || type.nil?

          other = found || find(name, nil)
          @other_type = other['type'] if other && other['type'] != type
          nil
        end

        # @return [Array(String, String, Boolean), nil] the parent identifier,
        #   its unit type and whether an `:inheritance` edge names that type
        #   (`parent_class` carries none: the child's type is a guess)
        def parent_of(unit)
          edge = Array(unit['dependencies']).find { |dep| dep.is_a?(Hash) && dep['via'].to_s == 'inheritance' }
          return [edge['target'], edge['type'], !edge['type'].nil?] if edge && edge['target']

          metadata = unit['metadata'].is_a?(Hash) ? unit['metadata'] : {}
          parent = metadata['parent_class']
          parent.is_a?(String) && !parent.empty? ? [parent.delete_prefix('::'), unit['type'], false] : nil
        end

        def state_caveats
          answer_level = level
          @unpublished_prepends.each do |prepend_level, unit, names|
            next if prepend_level > answer_level

            names.each do |name|
              @caveats << "#{unit['identifier']} calls `prepend #{name}`, and the index does not publish the " \
                          "methods of #{name}: if it defines #{@reference.name}, Ruby calls that definition first."
            end
          end
          chain_caveat(answer_level)
          path_caveat
          fallback_caveat
        end

        def fallback_caveat
          return unless @fallback && !installed

          if @fallback.steps.empty?
            return if chosen

            @caveats << 'Where Ruby runs none of the definitions above, the indexed chain may define no ' \
                        "#{@reference.name}."
            return
          end

          clauses = coalesced_fallback_steps(@fallback.steps).each_with_index.map do |step, index|
            fallback_clause(step, index.zero? ? 'it' : 'Ruby')
          end
          clauses << "the indexed chain may define no #{@reference.name}" unless @fallback.closed
          @caveats << "Where Ruby runs none of the definitions above, #{clauses.join('; otherwise ')}."
        end

        def coalesced_fallback_steps(steps)
          steps.each_with_object([]) do |step, grouped|
            if step.first == :macro && grouped.last&.first == :macros
              grouped.last[1] << step[1]
            elsif step.first == :macro
              grouped << [:macros, [step[1]], false]
            else
              grouped << step
            end
          end
        end

        def fallback_clause(step, subject)
          kind, payload, closing = step
          case kind
          when :macros
            calls = payload.map { |macro| "`#{macro.entry['defined_by']}` (#{published_line(macro)})" }
            "#{calls.join(', ')} may already have defined #{@reference.name}"
          when :definite
            "#{subject} calls the next definition of #{@reference.name}: #{published_line(payload)}"
          when :conditional
            where = Alternatives.where(payload.entry[MethodTable::CANDIDATE])
            "#{subject} may call the definition of #{@reference.name} at #{published_line(payload)} (#{where})"
          when :exhaustive
            lines = payload.map { |candidate| candidate.entry['line'] }
            "#{subject} calls one of the definitions of #{@reference.name} at lines #{join_or(lines)} of the " \
              "published source of #{payload.first.unit['identifier']}"
          when :unordered
            items = payload.map { |candidate| "#{candidate.concern} (#{published_line(candidate)})" }
            verb = closing ? 'calls' : 'may call'
            "#{subject} #{verb} one of the inlined concerns whose include order is not recorded: #{join_or(items)}"
          end
        end

        def join_or(items)
          return items.first.to_s if items.size <= 1

          "#{items[0...-1].join(', ')} or #{items.last}"
        end

        def published_line(candidate)
          "line #{candidate.entry['line']} of the published source of #{candidate.unit['identifier']}"
        end

        # An answer defined only on a path Ruby may not run, with no other
        # definition in that body to fall back to.
        def path_caveat
          reason = chosen && !installed && chosen.entry[MethodTable::CANDIDATE]
          return unless reason

          @caveats << "The definition at line #{chosen.entry['line']} of the published source is " \
                      "#{Alternatives.where(reason)}, so Ruby may not define #{@reference.name} there."
        end

        # A concern answer from the last unit read, when the chain stops short
        # of a framework root, is in doubt only if the concern may have come
        # through the unread superclass: then that superclass's own definition
        # comes first in Ruby. A concern mixed in at a level Woods read sits
        # before every unread superclass, so it needs no caveat. A chain that
        # ends at a framework root needs none either: a framework class holds
        # no application definition.
        def chain_caveat(answer_level)
          answered = chosen ? [chosen] : ambiguous
          return unless @stop && answer_level == @chain.size - 1 && answered.all? { |found| found.origin == :concern }

          unshown = answered.map(&:concern).uniq.reject { |concern| shown?(concern) }
          return if unshown.empty?

          @caveats << "No unit Woods read (#{@chain.map { |unit| unit['identifier'] }.join(', ')}) includes " \
                      "#{unshown.join(', ')} in its own body, so #{@unit['identifier']} includes " \
                      "#{unshown.size == 1 ? 'it' : 'them'} through a superclass Woods did not read " \
                      "(#{stop_why}); that superclass's own definition of #{@reference.name} could come first."
        end

        def stop_why
          @stop == :unrecorded ? "#{@chain.last['identifier']} records no parent class" : @stop_reason
        end

        # Definitions of one member in one body that a static reading cannot
        # order: the bodies of an `if` and its `else`, the branches of a
        # `case`, a modifier `def`, a `def` in a block of a call. The method
        # table marks each with {MethodTable::CANDIDATE}; it drops one that a
        # later plain `def` replaces, so sequential redefinition never
        # reaches here.
        module Alternatives
          WHERE = { 'conditional' => 'under a condition', 'block' => 'in a block of a call in the body' }.freeze

          module_function

          # The latest definitions of a body (+candidates+, latest first),
          # each on a path Ruby may not run, and the definition they would
          # replace in that body, which Ruby keeps when none of them runs.
          #
          # @param candidates [Array<Candidate>] one group, latest first
          # @return [Array<Candidate>] more than one when they cannot be ordered
          def of(candidates)
            run = candidates.take_while { |candidate| candidate.entry.key?(MethodTable::CANDIDATE) }
            return run if run.empty?

            following = candidates[run.size]
            following && following.origin != :possible_macro ? run + [following] : run
          end

          # The alternative Ruby defines, as the controller extractor recorded
          # it from `instance_method(name).source_location` in the running
          # application, when that line is exactly one alternative's.
          #
          # @param alternatives [Array<Candidate>]
          # @param unit [Hash] the asked owner's published unit
          # @param reference [Reference]
          # @return [Array(Hash, Candidate), nil] the record and the alternative
          def installed(alternatives, unit, reference)
            return unless reference.separator == '#'

            sources = unit.dig('metadata', 'action_sources')
            record = sources.is_a?(Hash) && sources[reference.name]
            return unless record.is_a?(Hash) && record['line'].is_a?(Integer)

            matched = alternatives.select do |candidate|
              !candidate.entry['file_unit'] && candidate.origin != :possible_macro &&
                candidate.unit['file_path'] == record['file'] && candidate.entry['file_line'] == record['line']
            end
            [record, matched.first] if matched.one?
          end

          # @param reason [String] a {MethodTable::CANDIDATE} value
          # @return [String] where such a definition is written
          def where(reason)
            WHERE.fetch(reason, 'on a path Ruby may not run')
          end
        end

        # Whether definitions of one body always define the name: an `if`,
        # `unless` or `case` with an `else` whose every branch runs one of the
        # exact candidate `def` nodes (matched by owner, side, visibility and
        # position) without an earlier exit, read by a Prism walk of that
        # body's source. A `def` written directly in a body is definite, never
        # one of them. What the walk cannot identify or prove is not covered.
        module Exhaustive
          EXIT_CALLS = %i[raise fail throw exit exit! abort].freeze
          ASSIGNMENTS = [Prism::LocalVariableWriteNode, Prism::InstanceVariableWriteNode,
                         Prism::ClassVariableWriteNode, Prism::GlobalVariableWriteNode,
                         Prism::ConstantWriteNode, Prism::ConstantPathWriteNode].freeze

          module_function

          # @param run [Array<Candidate>] candidates of one body
          # @param reference [Reference]
          # @return [Boolean]
          def call(run, reference)
            text, shift = source_of(run.first)
            return false unless text

            parsed = Woods::ParseCache.parse(text)
            return false if parsed.errors.any?

            offsets = matched_offsets(parsed.value, text, run, shift, reference)
            return false unless offsets

            body?(parsed.value.statements, offsets)
          end

          # Match every candidate in +run+ one-to-one to its exact `def` byte
          # offset in +root+ by owner, name, side, line range, visibility and
          # candidate kind. Returns nil when any published entry cannot
          # uniquely identify its node(s).
          def matched_offsets(root, text, run, shift, reference)
            expected = Hash.new(0)
            run.each do |candidate|
              signature = entry_signature(candidate.entry, shift)
              return nil unless signature

              expected[signature] += 1
            end

            actual = walker_entries(root, text, run.first, reference)
                     .group_by { |entry| entry_signature(reference.as_named(entry), 0) }
            offsets = Set.new
            expected.each do |signature, count|
              matches = actual[signature]
              return nil unless matches && matches.size == count

              matches.each { |entry| offsets << entry[MethodTable::Marks::OFFSET] }
            end
            offsets
          end

          def walker_entries(root, text, first, reference)
            owner = first.entry['owner']
            class_method_lines = ConcernClassMethods.own_lines(text, owner)
            MethodTable::Walker.new(offsets: true).call(root).select do |entry|
              next false unless entry['name'] == reference.name && entry['owner'] == owner

              if first.concern
                reference.concern_kind?(entry, class_method_lines)
              else
                reference.kind?(entry) && !class_method_lines.include?(entry['line'])
              end
            end
          end

          def entry_signature(entry, shift)
            return nil unless entry['line'].is_a?(Integer) && entry['end_line'].is_a?(Integer)

            [entry['name'], entry['owner'], entry['kind'], entry['line'] - shift, entry['end_line'] - shift,
             entry['visibility'], entry[MethodTable::CANDIDATE]]
          end

          # The text the candidate's lines count in, and their offset from it.
          def source_of(candidate)
            source = candidate.unit['source_code']
            return [source, 0] unless candidate.concern

            lines = source.is_a?(String) ? source.lines(chomp: true) : []
            block = MethodTable.named_blocks(lines).find { |_, _, name| name == candidate.concern }
            block ? [block[1], block[0] - 1] : nil
          end

          def body?(node, offsets)
            case node
            when Prism::StatementsNode
              node.body.each do |child|
                return true if body?(child, offsets)
                return false if may_exit?(child)
              end
              false
            when Prism::ClassNode, Prism::ModuleNode then body?(node.body, offsets)
            when Prism::SingletonClassNode
              node.expression.is_a?(Prism::SelfNode) && body?(node.body, offsets)
            when Prism::CallNode
              node.name == :class_methods && node.block.is_a?(Prism::BlockNode) && body?(node.block.body, offsets)
            when Prism::BeginNode
              begin_covered?(node) { |child| body?(child, offsets) }
            else covers?(node, offsets)
            end
          end

          # Whether running +node+ always runs one of the exact `def` nodes in
          # +offsets+ before any statement that can exit the branch.
          def runs?(node, offsets)
            case node
            when Prism::StatementsNode
              node.body.each do |child|
                return true if runs?(child, offsets)
                return false if may_exit?(child)
              end
              false
            when Prism::DefNode then offsets.include?(node.location.start_offset)
            when Prism::SingletonClassNode
              node.expression.is_a?(Prism::SelfNode) && runs?(node.body, offsets)
            when Prism::CallNode
              node.arguments&.arguments.to_a.each do |argument|
                return true if runs?(argument, offsets)
                return false if may_exit?(argument)
              end
              false
            when Prism::BeginNode
              begin_covered?(node) { |child| runs?(child, offsets) }
            else covers?(node, offsets)
            end
          end

          def begin_covered?(node)
            return true if yield(node.ensure_clause&.statements)

            rescues = rescue_clauses(node)
            return yield(node.statements) if rescues.empty?

            normal = yield(node.statements) ||
                     (!may_exit?(node.statements) && yield(node.else_clause&.statements))
            normal && rescues.all? { |clause| yield(clause.statements) }
          end

          def rescue_clauses(node)
            clauses = []
            clause = node.rescue_clause
            while clause
              clauses << clause
              clause = following(clause)
            end
            clauses
          end

          def may_exit?(node)
            return false unless node

            case node
            when Prism::ReturnNode, Prism::BreakNode, Prism::NextNode, Prism::RedoNode, Prism::RetryNode then true
            when Prism::CallNode
              exiting_call?(node) || may_exit?(node.receiver) ||
                node.arguments&.arguments.to_a.any? { |argument| may_exit?(argument) }
            when Prism::StatementsNode then node.body.any? { |child| may_exit?(child) }
            when Prism::IfNode, Prism::UnlessNode
              may_exit?(node.predicate) || may_exit?(node.statements) || may_exit?(following(node))
            when Prism::ElseNode then may_exit?(node.statements)
            when Prism::CaseNode, Prism::CaseMatchNode
              may_exit?(node.predicate) || node.conditions.any? { |cond| may_exit?(cond.statements) } ||
                may_exit?(following(node))
            when Prism::BeginNode
              may_exit?(node.statements) || rescue_clauses(node).any? { |clause| may_exit?(clause.statements) } ||
                may_exit?(node.else_clause&.statements) || may_exit?(node.ensure_clause&.statements)
            when Prism::ParenthesesNode then may_exit?(node.body)
            when Prism::AndNode, Prism::OrNode then may_exit?(node.left) || may_exit?(node.right)
            when *ASSIGNMENTS then may_exit?(node.value)
            # DefNode and LambdaNode do not execute their bodies when evaluated.
            else false
            end
          end

          def exiting_call?(node)
            return false unless EXIT_CALLS.include?(node.name)

            receiver = node.receiver
            receiver.nil? || receiver.is_a?(Prism::SelfNode) ||
              MethodTable::Names.constant_name(receiver)&.delete_prefix('::') == 'Kernel'
          end

          def covers?(node, offsets)
            bodies = clauses(node)
            !bodies.nil? && bodies.all? { |body| runs?(body, offsets) }
          end

          # Every body of a construct that runs one of them, or nil.
          def clauses(node)
            case node
            when Prism::IfNode, Prism::UnlessNode
              other = following(node)
              rest = case other
                     when Prism::ElseNode then [other.statements]
                     when Prism::IfNode then clauses(other)
                     end
              rest && [node.statements, *rest]
            when Prism::CaseNode, Prism::CaseMatchNode
              other = following(node)
              other && [*node.conditions.map(&:statements), other.statements]
            end
          end

          # The clause after an `if`, `unless` or `case`, by the name the
          # installed Prism gives it (`consequent` before Prism 1.2).
          def following(node)
            name = %i[subsequent else_clause consequent].find { |candidate| node.respond_to?(candidate) }
            node.public_send(name) if name
          end
        end

        # The name a unit's own class or module declaration has in its
        # published source, which is the name its method table records as
        # the owner. That is the identifier, except for a class an extractor
        # publishes as its own lexical range out of an enclosing class's body
        # (a nested job or PORO): the range opens `class Preview`, so its
        # definitions are owned by `Preview`, not by `Outer::Preview`.
        module WrittenName
          module_function

          # @param source [String, nil] the unit's published source
          # @param identifier [String] the unit's identifier
          # @return [String] the identifier when a declaration in the source
          #   qualifies to it; else the longest top-level declaration that
          #   names the identifier's trailing constants; else the identifier
          def call(source, identifier)
            return identifier unless source.is_a?(String)

            parsed = Woods::ParseCache.parse(source)
            return identifier if parsed.errors.any?

            top = declarations(parsed.value.statements, [], [], DeclarationName.new)
            return identifier if top.any? { |(_, inner)| inner.include?(identifier) }

            suffixes = top.map(&:first).select { |name| identifier.end_with?("::#{name}") }
            suffixes.max_by(&:length) || identifier
          end

          # [top-level declaration name, every qualified name declared in it]
          def declarations(node, nesting, found, names)
            ConcernClassMethods.statements(node).each do |statement|
              next unless statement.is_a?(Prism::ModuleNode) || statement.is_a?(Prism::ClassNode)

              inner = MethodTable::Names.declared(names, nesting, statement.constant_path)
              next unless inner

              found << [inner, []] if nesting.empty?
              found.last[1] << inner
              declarations(statement.body, [*nesting, inner], found, names)
            end
            found
          end
        end

        # Receiver-less calls written directly in a unit's own class or module
        # body, outside every `def`, that carry the member's name as a
        # literal positional argument: definitions the method table cannot
        # see, read by a Prism walk. A call Woods knows defines the name
        # (`attr_reader`, `alias_method`, `delegate`, ...) is a definition; any
        # other call but a name reference (visibility, callbacks, validations,
        # `helper_method`) may define it.
        #
        # An instance member is read from the body itself; a class member
        # from `define_singleton_method` in the body, from every call in its
        # `class << self` bodies, and from a call in the body Woods does not
        # know, which may define either side.
        module Macros
          # Calls that define the instance methods they name.
          DEFINERS = %w[attr attr_reader attr_writer attr_accessor alias_method define_method delegate
                        def_delegator def_instance_delegator def_delegators def_instance_delegators].freeze
          # Definers whose method takes the visibility in force where it is
          # called (or of a `private` the call is the argument of).
          SCOPED = %w[attr attr_reader attr_writer attr_accessor define_method].freeze
          # Definers that return the names they define, so a visibility call
          # they are passed to (`private delegate :x, to: :y`) applies to them.
          RETURNS_NAMES = [*SCOPED, 'delegate', 'alias_method'].freeze
          SINGLETON_DEFINER = 'define_singleton_method'
          VISIBILITY = %w[private protected public].freeze
          CLASS_VISIBILITY = %w[private_class_method public_class_method].freeze
          # Rails calls that define instance methods (each name and `name=`) in a
          # module the model includes when it is created, so its own body and
          # its concerns come before them: associations and attribute aliases,
          # and `accepts_nested_attributes_for` (`name_attributes=` only).
          GENERATED = %w[has_one has_many belongs_to has_and_belongs_to_many alias_attribute
                         accepts_nested_attributes_for].freeze
          # `composed_of` defines `name` and `name=` on the class itself.
          COMPOSED = 'composed_of'
          # `attribute` defines the same way, but Active Record skips a method
          # a superclass below it already implements, so every application
          # definition in the chain comes first.
          ATTRIBUTE = 'attribute'
          # `store_accessor` defines its accessors (the names after the store's)
          # in a module included at its first call, after the model's body.
          STORE = 'store_accessor'
          # Where Ruby ranks what a call defines; any other call defines on the
          # class itself, ranked by line with its `def`s.
          RANKS = GENERATED.to_h { |macro| [macro, :generated] }
                           .merge(STORE => :store, ATTRIBUTE => :fallback, COMPOSED => :own).freeze
          # `enum` options, besides its values: in the hash form each is
          # written with a leading underscore.
          ENUM_OPTIONS = %w[prefix suffix scopes default validate instance_methods].freeze
          # Calls whose methods are public wherever they are written.
          PUBLIC = [*GENERATED, STORE, ATTRIBUTE, COMPOSED, 'class_attribute', 'scope', 'enum'].freeze
          # Calls that name a method, a column, an association or a queue
          # without defining a method of that name.
          REFERENCES = %w[private protected public module_function private_class_method public_class_method
                          private_constant public_constant helper_method validate validates serialize
                          has_secure_token layout helper rescue_from delegate_missing_to attr_readonly normalizes
                          encrypts default_scope queue_as retry_on discard_on].freeze
          REFERENCE_PREFIX = /\A(?:(?:before|after|around|skip|prepend|append)_|validates_)/

          module_function

          # @param source [String, nil] the unit's published source
          # @param written_name [String] the unit's declaration name in it
          # @param reference [Reference]
          # @return [Array<Array(Hash, Boolean)>] a method table style entry
          #   (`defined_by`, `line`, `end_line`, and `visibility` or
          #   `alias_of` where they are known) for each call, and whether
          #   Woods knows that call defines the name
          def sites(source, written_name, reference)
            return [] unless source.is_a?(String)

            parsed = Woods::ParseCache.parse(source)
            return [] if parsed.errors.any?

            body, = Mixins.body_of(parsed.value.statements, [], written_name)
            statements = ConcernClassMethods.statements(body)
            if reference.separator == '#'
              return marked(scan(statements, reference, :instance), marks(statements, reference.name, VISIBILITY),
                            written_name)
            end

            found = scan(statements, reference, :class_body)
            later = marks(statements, reference.name, CLASS_VISIBILITY)
            statements.each do |node|
              next unless node.is_a?(Prism::SingletonClassNode) && node.expression.is_a?(Prism::SelfNode)

              inner = ConcernClassMethods.statements(node.body)
              found.concat(scan(inner, reference, :singleton_body))
              later.concat(marks(inner, reference.name, VISIBILITY))
            end
            marked(found, later, written_name)
          end

          # A visibility call naming the method after its definition sets
          # its visibility (`private :name`, `private_class_method :name`).
          def marked(found, marks, written_name)
            found.map do |entry, known, rank|
              mark = marks.select { |line, _| line > entry['line'] }.max_by(&:first)
              entry = entry.merge('visibility' => mark.last) if known && mark
              [entry.merge('owner' => written_name), known, rank]
            end
          end

          # [line, visibility] of each call among +statements+ named in
          # +calls+ that names +name+ as a literal argument.
          def marks(statements, name, calls)
            statements.filter_map do |node|
              next unless node.is_a?(Prism::CallNode) && node.receiver.nil? && calls.include?(node.name.to_s)
              next unless names(positional(node)).include?(name)

              [node.location.start_line, node.name.to_s.delete_suffix('_class_method')]
            end
          end

          # The calls among one body's statements, with the default
          # visibility each is written under.
          def scan(statements, reference, side)
            visibility = 'public'
            statements.flat_map do |node|
              if node.is_a?(Prism::CallNode) && node.receiver.nil? && VISIBILITY.include?(node.name.to_s)
                arguments = node.arguments&.arguments.to_a
                visibility = node.name.to_s if arguments.empty?
                next arguments.flat_map { |argument| site(argument, reference, side, visibility, node.name.to_s) }
              end
              site(node, reference, side, visibility)
            end
          end

          # +wrapped+ names the visibility call the node is the argument of.
          def site(node, reference, side, visibility, wrapped = nil)
            if node.is_a?(Prism::AliasMethodNode)
              return [] unless side != :class_body && literals(node.new_name) == [reference.name]

              return [[entry(node, 'alias', reference, alias_of: literals(node.old_name).first), true, :own]]
            end
            return [] unless node.is_a?(Prism::CallNode) && node.receiver.nil?

            macro = node.name.to_s
            verdict = defines(macro, node, reference.name, side)
            return [] unless verdict

            visibility = if verdict != :known then nil
                         elsif wrapped && RETURNS_NAMES.include?(macro) then wrapped
                         else known_visibility(macro, node, wrapped || visibility)
                         end
            alias_of = literals(positional(node)[1]).first if macro == 'alias_method'
            [[entry(node, macro, reference, visibility: visibility, alias_of: alias_of), verdict == :known,
              rank(macro, side)]]
          end

          # The visibility Ruby gives the method a known call defines, where it
          # is fixed: the one in force for `attr*` and `define_method`;
          # public for `delegate` unless `private: true`, and for the Rails
          # calls in {PUBLIC}. Nil otherwise.
          def known_visibility(macro, node, in_force)
            return in_force if SCOPED.include?(macro)
            return 'public' if PUBLIC.include?(macro)
            return nil unless macro == 'delegate'

            case keywords(node)['private']
            when nil, Prism::FalseNode then 'public'
            when Prism::TrueNode then 'private'
            end
          end

          # :known when the call defines +name+ on this side, :possible
          # when Woods does not know the call, nil otherwise.
          def defines(macro, node, name, side)
            arguments = positional(node)
            return rails_instance(macro, node, arguments, name, side) if RANKS.key?(macro)
            return class_attribute(keywords(node), names(arguments), name, side) if macro == 'class_attribute'
            return enum(node, arguments, name, side) if macro == 'enum'
            return side == :class_body && literals(arguments.first) == [name] ? :known : nil if macro == 'scope'

            if DEFINERS.include?(macro)
              return nil if side == :class_body

              return defined_names(macro, node, arguments).include?(name) ? :known : delegate_unknown(macro, node, name)
            end
            if macro == SINGLETON_DEFINER
              return side == :class_body && literals(arguments.first) == [name] ? :known : nil
            end
            return nil if REFERENCES.include?(macro) || macro.match?(REFERENCE_PREFIX)

            :possible if arguments.flat_map { |argument| literals(argument) }.include?(name)
          end

          # An enum's value methods on the instance side are in a module the
          # model includes at its first `enum` call; its scopes are defined on
          # the class itself.
          def rank(macro, side)
            macro == 'enum' && side == :instance ? :store : RANKS.fetch(macro, :own)
          end

          # `enum` defines, for each literal value, the scopes `value` and
          # `not_value` on the class side and `value?` and `value!` on the
          # instance side, renamed by `prefix:` and `suffix:` and left out by
          # `scopes: false` and `instance_methods: false`; an option that is
          # not a literal leaves them possible. The enum's own name is its
          # attribute's, which the call does not define. Positional
          # (`enum :status, [...]`) and hash (`enum status: [...]`) forms.
          def enum(node, arguments, name, side)
            return nil if side == :singleton_body

            verdicts = enum_definitions(node, arguments).map do |enum_name, values, options|
              enum_verdict(enum_name, values, options, name, side)
            end
            (%i[known possible] & verdicts).first
          end

          # [enum name, its literal values or nil, its options] for each enum
          # the call declares.
          def enum_definitions(node, arguments)
            options = keywords(node)
            enum_name = literals(arguments.first).first
            if enum_name
              values = arguments[1] ? enum_values(arguments[1]) : options.keys - ENUM_OPTIONS
              return [[enum_name, values, options.slice(*ENUM_OPTIONS)]]
            end
            settings = options.select { |key, _| key.start_with?('_') }.transform_keys { |key| key.delete_prefix('_') }
            options.reject { |key, _| key.start_with?('_') }.map { |key, value| [key, enum_values(value), settings] }
          end

          def enum_values(node)
            case node
            when Prism::ArrayNode then names([node])
            when Prism::HashNode, Prism::KeywordHashNode
              node.elements.filter_map { |element| element.is_a?(Prism::AssocNode) && literals(element.key).first }
            end
          end

          def enum_verdict(enum_name, values, options, name, side)
            switch = flag(options[side == :instance ? 'instance_methods' : 'scopes'], true)
            return nil if values.nil? || switch == false

            prefix = affix(options['prefix'], enum_name) { |value| "#{value}_" }
            suffix = affix(options['suffix'], enum_name) { |value| "_#{value}" }
            targets = if side == :instance
                        [name[/\A(.+)[?!]\z/, 1]].compact
                      else
                        [name, (name.delete_prefix('not_') if name.start_with?('not_'))].compact
                      end
            hit = values.product(targets).any? { |value, target| affixed?(target, value, prefix, suffix) }
            return nil unless hit

            [prefix, suffix, switch].include?(:unknown) ? :possible : :known
          end

          # An association, attribute or store accessor defines the instance
          # side only, a method and its writer: an association, `attribute`
          # and `alias_attribute` for their first argument only (the rest is a
          # scope, a type or the aliased attribute).
          def rails_instance(macro, node, arguments, name, side)
            return nil unless side == :instance
            return store_accessor(keywords(node), arguments, name) if macro == STORE
            if macro == 'accepts_nested_attributes_for'
              return names(arguments).map { |each| "#{each}_attributes=" }.include?(name) ? :known : nil
            end

            accessors(literals(arguments.first)).include?(name) ? :known : nil
          end

          # `store_accessor :store, :key, prefix:, suffix:` defines
          # `<prefix>key<suffix>` for each key after the store, as Active Record
          # names it; a prefix or suffix that is not a literal makes every name
          # it could give possible ({#affixed?}).
          def store_accessor(options, arguments, name)
            store = literals(arguments.first).first
            prefix = affix(options['prefix'], store) { |value| "#{value}_" }
            suffix = affix(options['suffix'], store) { |value| "_#{value}" }
            target = name.delete_suffix('=')
            return nil unless names(arguments.drop(1)).any? { |key| affixed?(target, key, prefix, suffix) }

            [prefix, suffix].include?(:unknown) ? :possible : :known
          end

          # Whether +name+ is +base+ under +prefix+ and +suffix+. An :unknown
          # prefix matches none or any one ending in `_` (the name equals the
          # base or ends with `_base`); an :unknown suffix likewise at the end.
          # Plain string comparison: +name+ is the caller's, so no pattern is
          # built from it or run over it.
          #
          # A literal affix fixes where the base can be, so it is checked once.
          # With both affixes unknown every occurrence of the base is a
          # candidate; {#occurrence?} finds them in one pass over the name.
          def affixed?(name, base, prefix, suffix)
            return false if base.empty?
            return false unless prefix == :unknown || name.start_with?(prefix)
            return false unless suffix == :unknown || name.end_with?(suffix)
            return base_at?(name, base, prefix.length, prefix, suffix) unless prefix == :unknown
            return base_at?(name, base, name.length - suffix.length - base.length, prefix, suffix) unless
              suffix == :unknown

            occurrence?(name.codepoints, base.codepoints) do |at, finish, text|
              (at.zero? || (at > 1 && text[at - 1] == JOINT)) &&
                (finish == text.length || (text.length - finish > 1 && text[finish] == JOINT))
            end
          end

          JOINT = '_'.ord

          # Whether the block accepts any occurrence of +pattern+ in +text+
          # (both codepoint arrays). Knuth-Morris-Pratt: each character of the
          # name is read once however the base overlaps itself, and nothing is
          # copied per occurrence. +name+ is the caller's, of any length.
          #
          # @yieldparam at [Integer] index of the occurrence's first character
          # @yieldparam finish [Integer] index after its last character
          # @yieldparam text [Array<Integer>]
          def occurrence?(text, pattern)
            fallback = fallbacks(pattern)
            matched = 0
            text.each_with_index do |char, index|
              matched = fallback[matched - 1] while matched.positive? && char != pattern[matched]
              matched += 1 if char == pattern[matched]
              next unless matched == pattern.length
              return true if yield(index - matched + 1, index + 1, text)

              matched = fallback[matched - 1]
            end
            false
          end

          # For each prefix of +pattern+, the length of its longest proper
          # prefix that is also its suffix: where the match resumes after a
          # mismatch.
          def fallbacks(pattern)
            table = Array.new(pattern.length, 0)
            matched = 0
            (1...pattern.length).each do |index|
              matched = table[matched - 1] while matched.positive? && pattern[index] != pattern[matched]
              matched += 1 if pattern[index] == pattern[matched]
              table[index] = matched
            end
            table
          end

          # Whether +base+ stands at the one place +at+ a literal affix leaves it.
          def base_at?(name, base, at, prefix, suffix)
            return false if at.negative? || name[at, base.length] != base

            head_fits?(name, at, prefix) && tail_fits?(name, at + base.length, suffix)
          end

          # A literal prefix ends exactly at +at+; an :unknown one is nothing,
          # or one or more characters then `_`.
          def head_fits?(name, at, prefix)
            return at == prefix.length unless prefix == :unknown

            at.zero? || (at > 1 && name[at - 1] == '_')
          end

          # A literal suffix starts exactly at +finish+; an :unknown one is
          # nothing, or `_` then one or more characters.
          def tail_fits?(name, finish, suffix)
            rest = name.length - finish
            return rest == suffix.length unless suffix == :unknown

            rest.zero? || (rest > 1 && name[finish] == '_')
          end

          # '' for no affix; the store's name for `true`; the literal's;
          # :unknown for any other value.
          def affix(node, store)
            case node
            when nil, Prism::FalseNode, Prism::NilNode then ''
            when Prism::TrueNode then store ? yield(store) : :unknown
            else
              value = literals(node).first
              value ? yield(value) : :unknown
            end
          end

          def accessors(named)
            named.flat_map { |each| [each, "#{each}="] }
          end

          # `class_attribute :x` defines `x`, `x=` and `x?` on the class side,
          # and on the instance side as its `instance_*` options allow (an
          # option that is not a literal leaves it possible).
          def class_attribute(options, named, name, side)
            base = name.sub(/[=?]\z/, '')
            return nil if side == :singleton_body || !named.include?(base)

            accessor = flag(options['instance_accessor'], true)
            reader = side == :class_body || flag(options['instance_reader'], accessor)
            writer = side == :class_body || flag(options['instance_writer'], accessor)
            predicate = both(reader, flag(options['instance_predicate'], true))
            { true => :known, unknown: :possible }[{ '=' => writer, '?' => predicate }.fetch(name[-1], reader)]
          end

          def flag(node, default)
            case node
            when nil then default
            when Prism::TrueNode then true
            when Prism::FalseNode then false
            else :unknown
            end
          end

          def both(first, second)
            return false if first == false || second == false

            first == true && second == true ? true : :unknown
          end

          def defined_names(macro, node, arguments)
            case macro
            when 'attr_writer' then names(arguments).map { |name| "#{name}=" }
            when 'attr_accessor' then names(arguments).flat_map { |name| [name, "#{name}="] }
            when 'alias_method', 'define_method' then literals(arguments.first)
            when 'delegate' then delegated(node, arguments)
            when 'def_delegator', 'def_instance_delegator' then literals(arguments[2] || arguments[1])
            when 'def_delegators', 'def_instance_delegators' then names(arguments.drop(1))
            else names(arguments)
            end
          end

          # `delegate :x, to: :y` defines x; with `prefix: true` it defines
          # y_x, and with `prefix: :p` p_x.
          def delegated(node, arguments)
            prefix = delegate_prefix(node)
            return [] if prefix == :unknown

            names(arguments).map { |name| prefix ? "#{prefix}_#{name}" : name }
          end

          # A `delegate` whose prefix is not a literal (a constant, or `true`
          # with a `to:` that is not one) may define each name as itself or
          # under any prefix ({#affixed?}).
          def delegate_unknown(macro, node, name)
            return nil unless macro == 'delegate' && delegate_prefix(node) == :unknown

            names(positional(node)).any? { |key| affixed?(name, key, :unknown, '') } ? :possible : nil
          end

          # @return [String, nil, :unknown] the prefix a `delegate` call adds
          def delegate_prefix(node)
            options = keywords(node)
            prefix = options['prefix']
            case prefix
            when nil, Prism::FalseNode, Prism::NilNode then nil
            when Prism::TrueNode
              target = literals(options['to']).first
              target ? target.delete_prefix('@') : :unknown
            else literals(prefix).first || :unknown
            end
          end

          def keywords(node)
            hash = node.arguments&.arguments.to_a.find { |argument| argument.is_a?(Prism::KeywordHashNode) }
            (hash ? hash.elements : []).each_with_object({}) do |element, found|
              next unless element.is_a?(Prism::AssocNode)

              key = literals(element.key).first
              found[key] = element.value if key
            end
          end

          def positional(node)
            node.arguments&.arguments.to_a.reject do |argument|
              argument.is_a?(Prism::KeywordHashNode) || argument.is_a?(Prism::BlockArgumentNode)
            end
          end

          def names(arguments)
            arguments.flat_map { |argument| literals(argument) }
          end

          def literals(node)
            MethodTable::Names.symbol_names(node)
          end

          def entry(node, macro, reference, visibility: nil, alias_of: nil)
            found = { 'name' => reference.name, 'kind' => reference.separator == '#' ? 'instance' : 'singleton',
                      'line' => node.location.start_line, 'end_line' => node.location.end_line,
                      'defined_by' => macro }
            found['visibility'] = visibility if visibility
            found['alias_of'] = alias_of if alias_of
            found
          end
        end

        # `include` and `prepend` calls written directly in a class or module
        # body, read by a Prism walk, and the lexical resolution of the
        # constants they name.
        module Mixins
          module_function

          # @param source [String, nil] published source, or a concern's
          #   decoded block
          # @param identifier [String] the class or module whose body is read
          # @param kinds [Array<Symbol>] the call names to read
          # @return [Array<Array(String, Array<String>)>] each mixed-in
          #   constant as written, with the lexical scopes it is written in
          #   (innermost first), nearest first in Ruby's order: the last call
          #   first, and the arguments of one call in their written order
          def calls(source, identifier, *kinds)
            return [] unless source.is_a?(String)

            parsed = Woods::ParseCache.parse(source)
            return [] if parsed.errors.any?

            body, scopes = body_of(parsed.value.statements, [], identifier)
            found = ConcernClassMethods.statements(body).select { |node| mixin_call?(node, kinds) }
            found.reverse.flat_map do |call|
              call.arguments.arguments.filter_map do |argument|
                name = MethodTable::Names.constant_name(argument)
                [name, scopes] if name
              end
            end
          end

          # The concern a written constant names, the way Ruby resolves it:
          # each enclosing lexical scope, innermost first, then the top level.
          # A name that resolves to no known concern, or that the scopes leave
          # open, is not resolved.
          #
          # @param name [String] the constant as written (`Foo`, `A::Foo`, `::Foo`)
          # @param scopes [Array<String>] qualified lexical scopes, innermost first
          # @param known [Array<String>] full names of the inlined concerns
          # @return [String, nil]
          def resolve(name, scopes, known)
            return (known.include?(name.delete_prefix('::')) ? name.delete_prefix('::') : nil) if name.start_with?('::')

            (scopes.map { |scope| "#{scope}::#{name}" } + [name]).find { |candidate| known.include?(candidate) }
          end

          def mixin_call?(node, kinds)
            node.is_a?(Prism::CallNode) && kinds.include?(node.name) && node.arguments &&
              (node.receiver.nil? || node.receiver.is_a?(Prism::SelfNode))
          end

          # The body of the class or module named +identifier+, and the
          # qualified names of the lexical scopes around and including it.
          def body_of(node, scopes, identifier, names = DeclarationName.new)
            ConcernClassMethods.statements(node).each do |statement|
              next unless statement.is_a?(Prism::ModuleNode) || statement.is_a?(Prism::ClassNode)

              inner = MethodTable::Names.declared(names, scopes.reverse, statement.constant_path)
              next unless inner
              return [statement.body, [inner, *scopes]] if inner == identifier

              found = body_of(statement.body, [inner, *scopes], identifier, names)
              return found if found.first
            end
            [nil, scopes]
          end
        end
      end
    end
  end
end
