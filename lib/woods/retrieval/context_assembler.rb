# frozen_string_literal: true

require_relative 'search_executor'
require_relative '../token_utils'
require_relative 'source_evidence'

module Woods
  module Retrieval
    # Transforms ranked search candidates into a token-budgeted context string
    # for LLM consumption.
    #
    # Allocates a fixed token budget in two passes:
    # - Structural (10% of the total budget): Always-included codebase overview
    # - Everything else splits what's LEFT after structural is carved out
    #   ({#compute_section_budgets}), not the total budget directly:
    #   - Framework context active: Primary 55%, Supporting 25%, Framework 20%
    #   - Framework context inactive: Primary 65%, Supporting 35%, Framework 0%
    #
    # @example
    #   assembler = ContextAssembler.new(metadata_store: store)
    #   result = assembler.assemble(candidates: ranked, classification: cls)
    #   result.context     # => "## User (model)\n..."
    #   result.tokens_used # => 4200
    #   result.sections    # => [:structural, :primary, :supporting]
    #
    class ContextAssembler
      DEFAULT_BUDGET = 8000 # tokens

      # Only +:structural+ is read directly ({#add_structural_section}) — it
      # is a fraction of the TOTAL budget. The other sections split what
      # remains after structural is carved out and have two different
      # fraction sets depending on +classification.framework_context+, which
      # a single flat hash can't express; see {FRAMEWORK_ACTIVE_ALLOCATION}
      # and {FRAMEWORK_INACTIVE_ALLOCATION}.
      BUDGET_ALLOCATION = {
        structural: 0.10
      }.freeze

      # Fractions of the REMAINING (post-structural) budget when the query
      # has framework context. Read by {#compute_section_budgets}.
      FRAMEWORK_ACTIVE_ALLOCATION = {
        primary: 0.55,
        supporting: 0.25,
        framework: 0.20
      }.freeze

      # Fractions of the REMAINING (post-structural) budget when the query
      # has no framework context — the framework section gets nothing, and
      # its share isn't proportionally added to primary/supporting.
      FRAMEWORK_INACTIVE_ALLOCATION = {
        primary: 0.65,
        supporting: 0.35
      }.freeze

      # Minimum token count for a section to be worth including.
      MIN_USEFUL_TOKENS = 200

      # Tight-budget threshold below which budget-aware packing caps rank #1's
      # truncation share so smaller high-ranked units can still fit behind it.
      TIGHT_BUDGET_THRESHOLD = 4000
      TIGHT_BUDGET_MIN_REMAINING = 1500
      RANK_ONE_TIGHT_SHARE = 0.65
      RANK_ONE_TIGHT_RESERVE = 600
      private_constant :TIGHT_BUDGET_THRESHOLD, :TIGHT_BUDGET_MIN_REMAINING,
                       :RANK_ONE_TIGHT_SHARE, :RANK_ONE_TIGHT_RESERVE

      # Default chars-per-token ratio. Delegates to {Woods::TokenUtils} —
      # the single source of truth — which uses 4.0 (OpenAI / tiktoken
      # cl100k_base average for Ruby source; see docs/TOKEN_BENCHMARK.md).
      # Callers embedding with BERT/WordPiece tokenizers (nomic-embed-text,
      # bge-*) should pass the tighter ratio from their TextPreparer
      # (~1.5–2.5) so truncation stays honest for that provider — or use
      # {TokenUtils.chars_per_token_for(:ollama)} for the shipped default.
      DEFAULT_CHARS_PER_TOKEN = TokenUtils::DEFAULT_CHARS_PER_TOKEN

      # @param metadata_store [#find] Store that resolves identifiers to unit data
      # @param budget [Integer] Total token budget
      # @param chars_per_token [Float] Tokenizer-calibrated char/token ratio used
      #   for truncation sizing. Match this to the embedding provider in use —
      #   {Woods::Embedding::TextPreparer#chars_per_token} exposes the live
      #   value from the indexing-time preparer.
      # @param token_counter [#count, nil] Optional exact tokenizer (typically
      #   {Woods::Embedding::TokenCounter}). When provided, token estimation
      #   uses the model's real WordPiece/BPE output instead of the
      #   `chars / chars_per_token` heuristic, which matters most for the
      #   Ollama path (ratios vary widely across Rails source, 1.5–2.5).
      #   The heuristic remains the fallback when the counter is nil or the
      #   tokenizer gem isn't installed.
      # @param budget_aware_packing [Boolean] When true, full-evidence section
      #   assembly skips oversized candidates past rank #1 to pack smaller
      #   complete units cleanly before truncating the first deferred candidate
      #   into remaining slack. Defaults to false to preserve legacy behavior.
      def initialize(metadata_store:, budget: DEFAULT_BUDGET,
                     chars_per_token: DEFAULT_CHARS_PER_TOKEN,
                     token_counter: nil,
                     budget_aware_packing: false)
        @metadata_store = metadata_store
        @budget = budget
        # Guard against 0 / negative / NaN ratios — any of those would make
        # `estimate_tokens` div-by-zero or return a negative budget, which
        # would silently truncate every section to empty. Fall back to the
        # default ratio rather than propagate the bogus input.
        ratio = chars_per_token.to_f
        @chars_per_token = ratio.positive? ? ratio : DEFAULT_CHARS_PER_TOKEN
        @token_counter = token_counter
        @budget_aware_packing = budget_aware_packing ? true : false
      end

      # @return [Float] the configured chars-per-token ratio
      attr_reader :chars_per_token

      # @return [#count, nil] the exact tokenizer, if one was injected
      attr_reader :token_counter

      # @return [Boolean] whether budget-aware packing is enabled
      def budget_aware_packing?
        @budget_aware_packing
      end

      # Assemble context from ranked candidates within token budget.
      #
      # @param candidates [Array<Candidate>] Ranked search candidates
      # @param classification [QueryClassifier::Classification] Query classification
      # @param structural_context [String, nil] Optional codebase overview text
      # @param budget [Integer, nil] Override token budget; falls back to @budget
      # @return [AssembledContext] Token-budgeted context with source attribution
      def assemble(**options)
        # Pipeline assemblers are shared by concurrent Ruby/HTTP callers. Keep
        # per-request metadata, query, mode and generation on a private worker.
        dup.send(:assemble_request, **options)
      end

      def assemble_request(candidates:, classification:, structural_context: nil, budget: nil,
                           evidence: 'full', query: nil, generation: nil)
        SourceEvidence.validate_mode!(evidence)
        @evidence_mode = evidence
        @evidence_query = query
        @evidence_generation = generation
        effective_budget = budget || @budget
        sections = []
        sources = []
        tokens_used = 0
        @skipped_missing_metadata = 0

        # Collapse +User#chunk_0+, +User#chunk_1+, … back to their base unit
        # BEFORE metadata lookup and section assembly. Chunk IDs are an
        # embedding-side concern — the metadata store is keyed by the base
        # identifier, and callers don't want the same unit formatted twice
        # just because multiple chunks matched the query.
        candidates = collapse_chunk_candidates(candidates)

        # Pre-fetch all candidate metadata in one batch query
        @unit_cache = @metadata_store.find_batch(candidates.map(&:identifier))

        # 1. Structural context (always first if provided)
        tokens_used = add_structural_section(sections, structural_context, tokens_used, effective_budget)

        # 2. Compute per-section budgets from remaining tokens
        remaining_budget = effective_budget - tokens_used
        if @budget_aware_packing && @evidence_mode == 'full'
          remaining_budget = [remaining_budget - reserve_section_separator_tokens(sections, candidates, classification),
                              0].max
        end
        budgets = compute_section_budgets(remaining_budget, classification)

        # 3. Primary, supporting, and framework sections
        add_result_sections(sections, sources, candidates, budgets)

        build_result(sections, sources, effective_budget, @skipped_missing_metadata)
      end

      private :assemble_request

      # Estimate token count. Prefers the injected {TokenCounter} — which
      # loads the provider's real tokenizer and returns exact counts — and
      # falls back to the configured chars-per-token ratio when no counter
      # is wired.
      #
      # @param text [String]
      # @return [Integer]
      def estimate_tokens(text)
        return 0 if text.nil? || text.empty?
        return @token_counter.count(text) if @token_counter

        (text.length / @chars_per_token).ceil
      end

      # Estimate token count for a single formatted unit (header + source).
      #
      # @param unit [Hash, nil] Unit data from metadata store
      # @return [Integer]
      def estimate_unit_tokens(unit)
        return 0 unless unit

        estimate_tokens(format_unit(unit, nil))
      end

      private

      # Suffix the Indexer appends when a single unit is split into multiple
      # embedding vectors (rails_source and other large units). Separator
      # is +#+ so it can never collide with a Ruby constant (+::+) or a
      # method ref (+#instance_method+) in an identifier.
      CHUNK_SUFFIX_PATTERN = /#chunk_\d+\z/
      private_constant :CHUNK_SUFFIX_PATTERN

      # Strip the +#chunk_N+ suffix from an identifier, if present.
      # +User#chunk_3+ → +User+; +User+ stays +User+.
      def base_identifier(identifier)
        identifier.sub(CHUNK_SUFFIX_PATTERN, '')
      end

      # Rewrite every candidate to point at its base identifier and keep only
      # the highest-scoring candidate per base unit. Preserves original score
      # ordering on the output so downstream +sort_by(-score)+ gets the same
      # input it would on an unchunked corpus.
      def collapse_chunk_candidates(candidates)
        best = {}
        candidates.each do |c|
          base = base_identifier(c.identifier)
          rewritten = c.identifier == base ? c : rewrite_identifier(c, base)
          best[base] = rewritten if best[base].nil? || rewritten.score > best[base].score
        end
        best.values
      end

      # Return a clone of +candidate+ with its identifier replaced. Kept as
      # its own method so the Candidate struct shape is referenced in exactly
      # one place — if SearchExecutor::Candidate grows fields, this is the
      # only spot to update.
      def rewrite_identifier(candidate, new_identifier)
        SearchExecutor::Candidate.new(
          identifier: new_identifier,
          score: candidate.score,
          source: candidate.source,
          metadata: candidate.metadata,
          matched_fields: candidate.matched_fields
        )
      end

      # Add structural context section if provided.
      #
      # @return [Integer] Updated tokens_used count
      def add_structural_section(sections, structural_context, tokens_used, effective_budget)
        return tokens_used unless structural_context

        budget = (effective_budget * BUDGET_ALLOCATION[:structural]).to_i
        text = truncate_to_budget(structural_context, budget)
        sections << { section: :structural, content: text }
        tokens_used + estimate_tokens(text)
      end

      # Partition candidates into the primary/supporting/framework sections
      # and append each section's content.
      #
      # The three sections are a strict PARTITION, not overlapping selects.
      # When the framework budget is active, framework-source candidates
      # (rails_source / gem_source) are formatted ONLY in the framework
      # section — previously a vector-sourced rails_source hit landed in
      # primary AND framework, spending both budgets on the same source
      # text (#186 / B-074). When the framework budget is zero (no
      # framework context), framework candidates stay in their natural
      # primary/supporting bucket, preserving the pre-fix behaviour.
      #
      # @param sections [Array<Hash>] Section accumulator (mutated)
      # @param sources [Array<Hash>] Source-attribution accumulator (mutated)
      # @param candidates [Array<Candidate>] Ranked, chunk-collapsed candidates
      # @param budgets [Hash<Symbol, Integer>] Per-section token budgets
      # @return [void]
      def add_result_sections(sections, sources, candidates, budgets)
        framework_active = budgets[:framework].positive?
        framework, local = if framework_active
                             candidates.partition { |c| framework_candidate?(c) }
                           else
                             [[], candidates]
                           end

        supporting_candidates, primary_candidates = local.partition { |c| c.source == :graph_expansion }
        budgets = reclaim_empty_supporting_budget(budgets, supporting_candidates)

        add_candidate_section(sections, sources, :primary, primary_candidates, budgets[:primary])
        add_candidate_section(sections, sources, :supporting, supporting_candidates, budgets[:supporting])
        add_candidate_section(sections, sources, :framework, framework, budgets[:framework]) if framework_active
      end

      # The supporting section only ever holds :graph_expansion candidates
      # ({#add_result_sections}), so a query where no graph expansion ran
      # reserves a supporting budget it can never spend. Rolling that
      # reservation into primary before assembly recovers it instead of
      # stranding it.
      #
      # @param budgets [Hash<Symbol, Integer>]
      # @param supporting_candidates [Array<Candidate>]
      # @return [Hash<Symbol, Integer>]
      def reclaim_empty_supporting_budget(budgets, supporting_candidates)
        return budgets unless supporting_candidates.empty?

        budgets.merge(primary: budgets[:primary] + budgets[:supporting], supporting: 0)
      end

      # Add a candidate-based section if candidates produce content.
      #
      # @return [void]
      def add_candidate_section(sections, sources, section_name, candidates, budget)
        return if candidates.empty?

        content, section_sources = assemble_section(candidates, budget)
        return if content.empty?

        sections << { section: section_name, content: content }
        sources.concat(section_sources)
      end

      # Compute token budgets for primary/supporting/framework sections from
      # {FRAMEWORK_ACTIVE_ALLOCATION} / {FRAMEWORK_INACTIVE_ALLOCATION}.
      #
      # @param remaining [Integer] Tokens available after structural
      # @param classification [QueryClassifier::Classification]
      # @return [Hash<Symbol, Integer>]
      def compute_section_budgets(remaining, classification)
        if classification.framework_context
          FRAMEWORK_ACTIVE_ALLOCATION.transform_values { |fraction| (remaining * fraction).to_i }
        else
          FRAMEWORK_INACTIVE_ALLOCATION.transform_values { |fraction| (remaining * fraction).to_i }
                                       .merge(framework: 0)
        end
      end

      # Assemble content for a single section within a token budget.
      #
      # @param candidates [Array<Candidate>] Candidates for this section
      # @param budget [Integer] Token budget for this section
      # @return [Array(String, Array<Hash>)] Content string and source attributions
      def assemble_section(candidates, budget)
        return assemble_budget_aware_section(candidates, budget) if @budget_aware_packing && @evidence_mode == 'full'

        content_parts = []
        sources = []
        tokens_used = 0

        candidates.sort_by { |c| -c.score }.each do |candidate|
          tokens_used = append_candidate(content_parts, sources, candidate, budget, tokens_used)
          break if tokens_used.nil?
        end

        [content_parts.join("\n\n"), sources]
      end

      # Reserve token budget for the "\n\n---\n\n" join separators between
      # active sections when budget-aware packing enforces a hard ceiling.
      def reserve_section_separator_tokens(sections, candidates, classification)
        present = candidates.select { |c| @unit_cache[c.identifier] }
        return 0 if present.empty?

        framework_active = classification.framework_context
        framework, local = framework_active ? present.partition { |c| framework_candidate?(c) } : [[], present]
        supporting, primary = local.partition { |c| c.source == :graph_expansion }

        section_count = (sections.empty? ? 0 : 1) +
                        (primary.empty? ? 0 : 1) +
                        (supporting.empty? ? 0 : 1) +
                        (framework_active && !framework.empty? ? 1 : 0)
        return 0 if section_count <= 1

        (section_count - 1) * estimate_tokens("\n\n---\n\n")
      end

      # Pack complete units cleanly before truncating any oversized candidate.
      # Reserves "\n\n" join-separator token costs so assembled text stays within
      # budget. Rank #1 is never demoted; on tight budgets with following
      # candidates, rank #1's truncation share is capped so smaller high-ranked
      # units still fit behind it instead of returning a single truncated unit.
      def assemble_budget_aware_section(candidates, budget)
        content_parts = []
        sources = []
        tokens_used = 0
        first_deferred = nil
        valid_candidates = []
        sep_tokens = estimate_tokens("\n\n")

        candidates.sort_by { |c| [-c.score, c.identifier.to_s] }.each do |candidate|
          unit = @unit_cache[candidate.identifier]
          if unit
            valid_candidates << [candidate, unit]
          else
            @skipped_missing_metadata += 1
          end
        end

        valid_candidates.each_with_index do |(candidate, unit), rank_idx|
          text = format_unit(unit, candidate)
          tokens = estimate_tokens(text)
          sep_cost = content_parts.empty? ? 0 : sep_tokens
          remaining = budget - tokens_used

          if tokens + sep_cost <= remaining
            content_parts << text
            sources << build_source_attribution(candidate, unit, tokens: tokens)
            tokens_used += tokens + sep_cost
          elsif rank_idx.zero?
            break unless remaining > MIN_USEFUL_TOKENS

            has_followers = valid_candidates.size > 1
            cap = rank_one_truncation_budget(budget, remaining, has_followers)
            truncated = truncate_to_budget(text, cap)
            break if truncated.empty?

            trunc_tokens = estimate_tokens(truncated)
            content_parts << truncated
            sources << build_source_attribution(candidate, unit, truncated: true, tokens: trunc_tokens)
            tokens_used += trunc_tokens
            break if cap >= remaining
          else
            first_deferred ||= [candidate, unit, text]
          end
        end

        if first_deferred
          sep_cost = content_parts.empty? ? 0 : sep_tokens
          remaining = budget - tokens_used - sep_cost
          if remaining > MIN_USEFUL_TOKENS
            candidate, unit, text = first_deferred
            truncated = truncate_to_budget(text, remaining)
            unless truncated.empty?
              content_parts << truncated
              sources << build_source_attribution(candidate, unit, truncated: true, tokens: estimate_tokens(truncated))
            end
          end
        end

        [content_parts.join("\n\n"), sources]
      end

      def rank_one_truncation_budget(section_budget, remaining, has_followers)
        return remaining unless has_followers
        return remaining unless section_budget <= TIGHT_BUDGET_THRESHOLD && remaining >= TIGHT_BUDGET_MIN_REMAINING

        cap = [(section_budget * RANK_ONE_TIGHT_SHARE).to_i, remaining - RANK_ONE_TIGHT_RESERVE].min
        cap > MIN_USEFUL_TOKENS ? cap : remaining
      end

      # Append a single candidate to the section. Returns updated tokens_used, or nil to stop.
      def append_candidate(parts, sources, candidate, budget, tokens_used)
        unit = @unit_cache[candidate.identifier]
        unless unit
          # Vector search matched an identifier the metadata store no longer
          # has (a stale vector for a deleted/renamed unit). Counted so
          # callers can distinguish "nothing matched" from "matches existed
          # but the index is stale" instead of a silent empty section.
          @skipped_missing_metadata += 1
          return tokens_used
        end

        if @evidence_mode != 'full'
          return append_compact_candidate(parts, sources, candidate, unit, budget, tokens_used)
        end

        text = format_unit(unit, candidate)
        tokens = estimate_tokens(text)
        remaining = budget - tokens_used

        if tokens <= remaining
          parts << text
          sources << build_source_attribution(candidate, unit, tokens: tokens)
          tokens_used + tokens
        elsif remaining > MIN_USEFUL_TOKENS
          truncated = truncate_to_budget(text, remaining)
          parts << truncated
          sources << build_source_attribution(candidate, unit, truncated: true, tokens: estimate_tokens(truncated))
          nil
        end
      end

      def append_compact_candidate(parts, sources, candidate, unit, budget, tokens_used)
        header = "## #{unit_field(unit, :identifier)} (#{unit_field(unit, :type)})\n" \
                 "#{SourceContributors.label(unit)}\n\n"
        remaining = budget - tokens_used
        return tokens_used unless remaining.positive?

        evidence = SourceEvidence.new(unit: unit, query: @evidence_query, generation: @evidence_generation)
                                 .render(mode: @evidence_mode, budget: remaining,
                                         counter: ->(text) { estimate_tokens(header + text) })
        return tokens_used if evidence.text.empty?

        text = header + evidence.text
        tokens = estimate_tokens(text)
        parts << text
        sources << build_source_attribution(candidate, unit, tokens: tokens).merge(evidence: evidence.provenance)
        tokens_used + tokens
      end

      # Format a unit for inclusion in context.
      #
      # @param unit [Hash] Unit data from metadata store
      # @param candidate [Candidate] The search candidate
      # @return [String]
      def format_unit(unit, _candidate)
        identifier = unit_field(unit, :identifier)
        type = unit_field(unit, :type)
        source = unit_field(unit, :source_code) || ''

        <<~UNIT.strip
          ## #{identifier} (#{type})
          #{SourceContributors.label(unit)}

          #{source}
        UNIT
      end

      # Build source attribution hash for a candidate.
      #
      # @param tokens [Integer, nil] estimated tokens of the text appended for
      #   this source — the truncated text when the unit was cut to fit, so the
      #   figures sum to (at most) the context's +tokens_used+. The evaluator's
      #   +token_efficiency+ is computed from these.
      # @return [Hash]
      def build_source_attribution(candidate, unit, truncated: false, tokens: nil)
        attribution = {
          identifier: unit_field(unit, :identifier) || candidate.identifier,
          type: unit_field(unit, :type),
          score: candidate.score,
          file_path: unit_field(unit, :file_path)
        }
        attribution.merge!(SourceContributors.attribution(unit))
        attribution[:truncated] = true if truncated
        attribution[:tokens] = tokens if tokens
        attribution
      end

      # Read a field from a unit hash, accepting either symbol or string keys.
      #
      # @param unit [Hash]
      # @param key [Symbol]
      # @return [Object, nil]
      def unit_field(unit, key)
        unit[key] || unit[key.to_s]
      end

      # Check if a candidate is framework source.
      #
      # Reads +candidate.metadata+ first, then falls back to the assembled
      # +@unit_cache+ entry. A real graph-expansion candidate always carries
      # +metadata: {}+ (see {SearchExecutor#execute_graph}), so relying on
      # +candidate.metadata+ alone silently misses every graph-expanded
      # framework unit — they'd never partition out of primary/supporting
      # into the framework section.
      #
      # @param candidate [Candidate]
      # @return [Boolean]
      def framework_candidate?(candidate)
        type = type_from_candidate_metadata(candidate) || type_from_unit_cache(candidate)
        %w[rails_source gem_source].include?(type.to_s)
      end

      # @param candidate [Candidate]
      # @return [String, Symbol, nil]
      def type_from_candidate_metadata(candidate)
        metadata = candidate.metadata
        return nil unless metadata

        metadata[:type] || metadata['type']
      end

      # @param candidate [Candidate]
      # @return [String, Symbol, nil]
      def type_from_unit_cache(candidate)
        unit = @unit_cache[candidate.identifier]
        return nil unless unit

        unit_field(unit, :type)
      end

      # Truncate text to fit within a token budget.
      #
      # @param text [String]
      # @param token_budget [Integer]
      # @return [String]
      def truncate_to_budget(text, token_budget)
        return text if estimate_tokens(text) <= token_budget

        # Target-char sizing uses the effective ratio: the provider's live
        # ratio when we have an exact counter, otherwise @chars_per_token.
        # 10 % safety margin keeps us below the budget after the imprecise
        # tokenizer runs again on the truncated output.
        target_chars = (token_budget * effective_chars_per_token * 0.9).to_i
        marker = "\n... [truncated]"
        initial = text[0...target_chars] + marker
        return initial unless @budget_aware_packing && estimate_tokens(initial) > token_budget

        # Token density can vary within a unit. Keep only a measured fit,
        # including the marker, even if the tokenizer merges adjacent tokens.
        low = 0
        high = [target_chars, text.length].min
        while low + 1 < high
          mid = (low + high) / 2
          if estimate_tokens(text[0...mid] + marker) <= token_budget
            low = mid
          else
            high = mid
          end
        end
        low.positive? ? text[0...low] + marker : ''
      end

      # Effective chars-per-token for chunk-size sizing. When an exact
      # counter is present, prefer its native ratio (e.g. 1.2 for
      # nomic-embed-text) so truncation and estimation agree. Falls back
      # to the configured ratio if the counter reports 0 or a non-positive
      # value (which would make truncation target zero chars).
      def effective_chars_per_token
        if @token_counter.respond_to?(:chars_per_token) && @token_counter.chars_per_token
          ratio = @token_counter.chars_per_token.to_f
          return ratio if ratio.positive?
        end
        @chars_per_token
      end

      # Build the final AssembledContext result.
      #
      # @param sections [Array<Hash>] Assembled sections
      # @param sources [Array<Hash>] Source attributions
      # @param effective_budget [Integer] The budget actually used for assembly
      # @param skipped_missing_metadata [Integer] Candidates dropped because the
      #   metadata store had no record for their identifier (stale vector)
      # @return [AssembledContext]
      def build_result(sections, sources, effective_budget, skipped_missing_metadata)
        context = sections.map { |s| s[:content] }.join("\n\n---\n\n")
        AssembledContext.new(
          context: context,
          tokens_used: estimate_tokens(context),
          budget: effective_budget,
          sources: sources.uniq,
          sections: sections.map { |s| s[:section] },
          skipped_missing_metadata: skipped_missing_metadata
        )
      end
    end

    # Result of context assembly.
    #
    # +skipped_missing_metadata+ counts candidates whose identifier had no
    # entry in the metadata store — a stale vector left behind by a deleted
    # or renamed unit. A nonzero count alongside empty +sources+ means the
    # index needs re-embedding, not that the query had no matches.
    AssembledContext = Struct.new(:context, :tokens_used, :budget, :sources, :sections,
                                  :skipped_missing_metadata, keyword_init: true)
  end
end
