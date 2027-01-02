# frozen_string_literal: true

require 'spec_helper'
require 'woods/retrieval/search_executor'
require 'woods/retrieval/query_classifier'
require 'woods/retrieval/context_assembler'
require 'woods/storage/metadata_store'
# instance_double(Woods::Embedding::TokenCounter) only verifies when the
# constant is loaded; require it here so the spec passes standalone.
require 'woods/embedding/token_counter'

RSpec.describe Woods::Retrieval::ContextAssembler do
  let(:metadata_store) { instance_double(Woods::Storage::MetadataStore::Interface) }
  let(:budget) { 8000 }
  let(:assembler) { described_class.new(metadata_store: metadata_store, budget: budget) }

  def candidate(identifier:, score:, source: :vector, metadata: {})
    Woods::Retrieval::SearchExecutor::Candidate.new(
      identifier: identifier,
      score: score,
      source: source,
      metadata: metadata
    )
  end

  def classification(intent: :understand, scope: :focused, target_type: nil, framework_context: false)
    Woods::Retrieval::QueryClassifier::Classification.new(
      intent: intent,
      scope: scope,
      target_type: target_type,
      framework_context: framework_context,
      keywords: []
    )
  end

  def unit_data(identifier:, type: :model, file_path: 'app/models/user.rb', source_code: 'class User; end')
    {
      identifier: identifier,
      type: type,
      file_path: file_path,
      source_code: source_code
    }
  end

  before do
    allow(metadata_store).to receive(:find).and_return(nil)
    # find_batch delegates to individual find stubs
    allow(metadata_store).to receive(:find_batch) do |ids|
      ids.each_with_object({}) do |id, result|
        data = metadata_store.find(id)
        result[id] = data if data
      end
    end
  end

  # ── #assemble ──────────────────────────────────────────────────────

  describe '#assemble' do
    it 'returns an AssembledContext struct' do
      result = assembler.assemble(candidates: [], classification: classification)

      expect(result).to be_a(Woods::Retrieval::AssembledContext)
      expect(result).to respond_to(:context, :tokens_used, :budget, :sources, :sections)
    end

    it 'returns empty context for no candidates' do
      result = assembler.assemble(candidates: [], classification: classification)

      expect(result.context).to eq('')
      expect(result.tokens_used).to eq(0)
      expect(result.sources).to eq([])
    end

    it 'includes budget in result' do
      result = assembler.assemble(candidates: [], classification: classification)
      expect(result.budget).to eq(8000)
    end
  end

  # ── Structural context ─────────────────────────────────────────────

  describe 'structural context' do
    it 'places structural context first when provided' do
      allow(metadata_store).to receive(:find).with('User').and_return(
        unit_data(identifier: 'User')
      )

      result = assembler.assemble(
        candidates: [candidate(identifier: 'User', score: 0.9)],
        classification: classification,
        structural_context: '# Codebase Overview'
      )

      expect(result.sections.first).to eq(:structural)
      expect(result.context).to start_with('# Codebase Overview')
    end

    it 'works without structural context' do
      allow(metadata_store).to receive(:find).with('User').and_return(
        unit_data(identifier: 'User')
      )

      result = assembler.assemble(
        candidates: [candidate(identifier: 'User', score: 0.9)],
        classification: classification
      )

      expect(result.sections).not_to include(:structural)
    end
  end

  # ── Primary results ────────────────────────────────────────────────

  describe 'primary results' do
    it 'includes non-graph-expansion candidates in primary section' do
      allow(metadata_store).to receive(:find).with('User').and_return(
        unit_data(identifier: 'User', source_code: 'class User < ApplicationRecord; end')
      )

      result = assembler.assemble(
        candidates: [candidate(identifier: 'User', score: 0.9, source: :vector)],
        classification: classification
      )

      expect(result.sections).to include(:primary)
      expect(result.context).to include('User')
      expect(result.context).to include('class User')
    end

    it 'orders candidates by score within section' do
      allow(metadata_store).to receive(:find).with('First').and_return(
        unit_data(identifier: 'First', source_code: 'FIRST_CONTENT')
      )
      allow(metadata_store).to receive(:find).with('Second').and_return(
        unit_data(identifier: 'Second', source_code: 'SECOND_CONTENT')
      )

      result = assembler.assemble(
        candidates: [
          candidate(identifier: 'Second', score: 0.5),
          candidate(identifier: 'First', score: 0.9)
        ],
        classification: classification
      )

      first_pos = result.context.index('FIRST_CONTENT')
      second_pos = result.context.index('SECOND_CONTENT')
      expect(first_pos).to be < second_pos
    end

    it 'skips candidates not found in metadata store' do
      allow(metadata_store).to receive(:find).with('Missing').and_return(nil)
      allow(metadata_store).to receive(:find).with('Found').and_return(
        unit_data(identifier: 'Found', source_code: 'FOUND_CONTENT')
      )

      result = assembler.assemble(
        candidates: [
          candidate(identifier: 'Missing', score: 0.9),
          candidate(identifier: 'Found', score: 0.8)
        ],
        classification: classification
      )

      expect(result.context).to include('FOUND_CONTENT')
      source_ids = result.sources.map { |s| s[:identifier] }
      expect(source_ids).not_to include('Missing')
      expect(result.skipped_missing_metadata).to eq(1)
    end

    it 'counts every candidate as skipped when the metadata store has nothing for any of them' do
      allow(metadata_store).to receive(:find).with('StaleOne').and_return(nil)
      allow(metadata_store).to receive(:find).with('StaleTwo').and_return(nil)

      result = assembler.assemble(
        candidates: [
          candidate(identifier: 'StaleOne', score: 0.9),
          candidate(identifier: 'StaleTwo', score: 0.8)
        ],
        classification: classification
      )

      expect(result.sources).to eq([])
      expect(result.skipped_missing_metadata).to eq(2)
    end

    it 'reports zero skipped when every candidate resolves' do
      allow(metadata_store).to receive(:find).with('Found').and_return(
        unit_data(identifier: 'Found', source_code: 'FOUND_CONTENT')
      )

      result = assembler.assemble(
        candidates: [candidate(identifier: 'Found', score: 0.8)],
        classification: classification
      )

      expect(result.skipped_missing_metadata).to eq(0)
    end
  end

  # ── Supporting context ─────────────────────────────────────────────

  describe 'supporting context' do
    it 'separates graph_expansion candidates into supporting section' do
      allow(metadata_store).to receive(:find).with('Primary').and_return(
        unit_data(identifier: 'Primary', source_code: 'PRIMARY')
      )
      allow(metadata_store).to receive(:find).with('Expanded').and_return(
        unit_data(identifier: 'Expanded', source_code: 'EXPANDED')
      )

      result = assembler.assemble(
        candidates: [
          candidate(identifier: 'Primary', score: 0.9, source: :vector),
          candidate(identifier: 'Expanded', score: 0.5, source: :graph_expansion)
        ],
        classification: classification
      )

      expect(result.sections).to include(:primary, :supporting)
      expect(result.context).to include('PRIMARY')
      expect(result.context).to include('EXPANDED')
    end

    # Behavior change: the supporting section only ever holds
    # :graph_expansion candidates, so a query with none reserves a
    # supporting budget it can never spend. That reservation now rolls
    # into primary instead of going unused.
    it 'reclaims an unused supporting budget into primary when no graph_expansion candidates exist' do
      sized_assembler = described_class.new(metadata_store: metadata_store, budget: 1000)
      # ~715 estimated tokens: over the un-reclaimed 65% primary share
      # (650) but within the reclaimed 100% share (1000).
      allow(metadata_store).to receive(:find).with('Big').and_return(
        unit_data(identifier: 'Big', source_code: 'x' * 2800)
      )

      result = sized_assembler.assemble(
        candidates: [candidate(identifier: 'Big', score: 0.9, source: :vector)],
        classification: classification
      )

      expect(result.sections).to eq(%i[primary])
      expect(result.context).not_to include('... [truncated]')
    end
  end

  # ── Framework context ──────────────────────────────────────────────

  describe 'framework context' do
    it 'includes framework section when classification has framework_context' do
      allow(metadata_store).to receive(:find).with('RailsSource').and_return(
        unit_data(identifier: 'RailsSource', type: :rails_source, source_code: 'FRAMEWORK')
      )

      result = assembler.assemble(
        candidates: [
          candidate(identifier: 'RailsSource', score: 0.8, metadata: { type: 'rails_source' })
        ],
        classification: classification(framework_context: true)
      )

      expect(result.sections).to include(:framework)
      expect(result.context).to include('FRAMEWORK')
    end

    it 'excludes framework section when classification lacks framework_context' do
      allow(metadata_store).to receive(:find).with('RailsSource').and_return(
        unit_data(identifier: 'RailsSource', type: :rails_source, source_code: 'FRAMEWORK')
      )

      result = assembler.assemble(
        candidates: [
          candidate(identifier: 'RailsSource', score: 0.8, metadata: { type: 'rails_source' })
        ],
        classification: classification(framework_context: false)
      )

      expect(result.sections).not_to include(:framework)
    end

    # Regression — #186 / B-074. The primary section was built by
    # reject(:graph_expansion), which kept vector-sourced rails_source/
    # gem_source hits, while the framework section selected
    # framework_candidate? over the SAME list — so a framework-source top
    # hit was formatted twice, spending both budgets on identical text.
    describe 'framework/primary partition (#186)' do
      it 'formats a framework-source vector hit exactly once when the framework budget is active' do
        allow(metadata_store).to receive(:find).with('ActiveRecord::Base').and_return(
          unit_data(identifier: 'ActiveRecord::Base', type: :rails_source,
                    file_path: 'activerecord/lib/active_record/base.rb',
                    source_code: 'FRAMEWORK_SOURCE_TEXT')
        )
        allow(metadata_store).to receive(:find).with('User').and_return(
          unit_data(identifier: 'User', source_code: 'APP_SOURCE_TEXT')
        )

        result = assembler.assemble(
          candidates: [
            candidate(identifier: 'ActiveRecord::Base', score: 0.95, source: :vector,
                      metadata: { type: 'rails_source' }),
            candidate(identifier: 'User', score: 0.8, source: :vector, metadata: { type: 'model' })
          ],
          classification: classification(framework_context: true)
        )

        expect(result.context.scan('FRAMEWORK_SOURCE_TEXT').size).to eq(1)
        expect(result.context.scan('APP_SOURCE_TEXT').size).to eq(1)
        expect(result.sections).to eq(%i[primary framework])
      end

      it 'keeps a framework-source hit in primary (once) when the framework budget is inactive' do
        allow(metadata_store).to receive(:find).with('ActiveRecord::Base').and_return(
          unit_data(identifier: 'ActiveRecord::Base', type: :rails_source,
                    file_path: 'activerecord/lib/active_record/base.rb',
                    source_code: 'FRAMEWORK_SOURCE_TEXT')
        )

        result = assembler.assemble(
          candidates: [
            candidate(identifier: 'ActiveRecord::Base', score: 0.95, source: :vector,
                      metadata: { type: 'rails_source' })
          ],
          classification: classification(framework_context: false)
        )

        expect(result.context.scan('FRAMEWORK_SOURCE_TEXT').size).to eq(1)
        expect(result.sections).to eq(%i[primary])
      end

      it 'moves a graph-expansion framework candidate out of supporting into framework' do
        # metadata: {} matches what SearchExecutor#execute_graph actually
        # produces for a graph-expansion candidate — the type comes from
        # the unit cache (via `find`), not the candidate's inline metadata.
        allow(metadata_store).to receive(:find).with('Expanded').and_return(
          unit_data(identifier: 'Expanded', source_code: 'EXPANDED_TEXT')
        )
        allow(metadata_store).to receive(:find).with('ActionController::Base').and_return(
          unit_data(identifier: 'ActionController::Base', type: :rails_source,
                    source_code: 'FRAMEWORK_EXPANSION_TEXT')
        )

        result = assembler.assemble(
          candidates: [
            candidate(identifier: 'Expanded', score: 0.6, source: :graph_expansion, metadata: {}),
            candidate(identifier: 'ActionController::Base', score: 0.5, source: :graph_expansion, metadata: {})
          ],
          classification: classification(framework_context: true)
        )

        expect(result.context.scan('FRAMEWORK_EXPANSION_TEXT').size).to eq(1)
        expect(result.sections).to eq(%i[supporting framework])
      end
    end
  end

  # ── Token budget ───────────────────────────────────────────────────

  describe 'token budget' do
    it 'respects total token budget' do
      # Create a unit with known large content
      large_source = 'x' * 50_000 # ~14,286 tokens
      allow(metadata_store).to receive(:find).with('Large').and_return(
        unit_data(identifier: 'Large', source_code: large_source)
      )

      result = assembler.assemble(
        candidates: [candidate(identifier: 'Large', score: 0.9)],
        classification: classification
      )

      expect(result.tokens_used).to be <= budget + 100 # small overhead tolerance
    end

    it 'truncates content when it exceeds section budget' do
      large_source = 'x' * 50_000
      allow(metadata_store).to receive(:find).with('Large').and_return(
        unit_data(identifier: 'Large', source_code: large_source)
      )

      result = assembler.assemble(
        candidates: [candidate(identifier: 'Large', score: 0.9)],
        classification: classification
      )

      expect(result.context).to include('... [truncated]')
    end

    it 'fits multiple candidates within budget' do
      %w[A B C].each do |id|
        allow(metadata_store).to receive(:find).with(id).and_return(
          unit_data(identifier: id, source_code: "class #{id}; end")
        )
      end

      result = assembler.assemble(
        candidates: [
          candidate(identifier: 'A', score: 0.9),
          candidate(identifier: 'B', score: 0.8),
          candidate(identifier: 'C', score: 0.7)
        ],
        classification: classification
      )

      expect(result.context).to include('class A', 'class B', 'class C')
      expect(result.sources.size).to eq(3)
    end

    it 'uses custom budget when provided' do
      small_assembler = described_class.new(metadata_store: metadata_store, budget: 500)

      allow(metadata_store).to receive(:find).with('Unit').and_return(
        unit_data(identifier: 'Unit', source_code: 'x' * 5000)
      )

      result = small_assembler.assemble(
        candidates: [candidate(identifier: 'Unit', score: 0.9)],
        classification: classification
      )

      expect(result.budget).to eq(500)
      expect(result.context).to include('... [truncated]')
    end

    it 'overrides instance budget when budget: keyword arg is passed to assemble' do
      # Assembler initialized with 8000, but caller passes 2000
      allow(metadata_store).to receive(:find).with('Unit').and_return(
        unit_data(identifier: 'Unit', source_code: 'class Unit; end')
      )

      result = assembler.assemble(
        candidates: [candidate(identifier: 'Unit', score: 0.9)],
        classification: classification,
        budget: 2000
      )

      expect(result.budget).to eq(2000)
    end

    it 'falls back to instance budget when budget: keyword arg is nil' do
      allow(metadata_store).to receive(:find).with('Unit').and_return(
        unit_data(identifier: 'Unit', source_code: 'class Unit; end')
      )

      result = assembler.assemble(
        candidates: [candidate(identifier: 'Unit', score: 0.9)],
        classification: classification,
        budget: nil
      )

      expect(result.budget).to eq(8000)
    end
  end

  # ── Source attribution ─────────────────────────────────────────────

  describe 'source attribution' do
    it 'includes identifier, type, score, and file_path in sources' do
      allow(metadata_store).to receive(:find).with('User').and_return(
        unit_data(identifier: 'User', type: :model, file_path: 'app/models/user.rb')
      )

      result = assembler.assemble(
        candidates: [candidate(identifier: 'User', score: 0.85)],
        classification: classification
      )

      source = result.sources.first
      expect(source[:identifier]).to eq('User')
      expect(source[:type]).to eq(:model)
      expect(source[:score]).to eq(0.85)
      expect(source[:file_path]).to eq('app/models/user.rb')
    end

    it 'marks truncated sources' do
      large_source = 'x' * 50_000
      allow(metadata_store).to receive(:find).with('Large').and_return(
        unit_data(identifier: 'Large', source_code: large_source)
      )

      result = assembler.assemble(
        candidates: [candidate(identifier: 'Large', score: 0.9)],
        classification: classification
      )

      truncated_sources = result.sources.select { |s| s[:truncated] }
      expect(truncated_sources).not_to be_empty
    end

    # F11. `token_efficiency` used to be computed from unit counts because
    # sources carried no per-unit token figure; each source now reports the
    # estimated tokens of the text that was actually appended for it.
    it 'reports the rendered token count of each source' do
      allow(metadata_store).to receive(:find).with('User').and_return(
        unit_data(identifier: 'User', source_code: 'class User; end')
      )
      allow(metadata_store).to receive(:find).with('Post').and_return(
        unit_data(identifier: 'Post', type: :model, file_path: 'app/models/post.rb',
                  source_code: "class Post\n#{'  belongs_to :user\n' * 40}end")
      )

      result = assembler.assemble(
        candidates: [candidate(identifier: 'User', score: 0.9), candidate(identifier: 'Post', score: 0.8)],
        classification: classification
      )

      tokens = result.sources.to_h { |s| [s[:identifier], s[:tokens]] }
      expect(tokens.values).to all(be_a(Integer).and(be_positive))
      expect(tokens['Post']).to be > tokens['User']
      expect(tokens.values.sum).to be <= result.tokens_used
    end

    it 'reports the tokens that fit, not the full unit, for a truncated source' do
      allow(metadata_store).to receive(:find).with('Large').and_return(
        unit_data(identifier: 'Large', source_code: 'x' * 50_000)
      )

      result = assembler.assemble(
        candidates: [candidate(identifier: 'Large', score: 0.9)],
        classification: classification
      )

      source = result.sources.first
      expect(source[:truncated]).to be(true)
      expect(source[:tokens]).to be <= result.tokens_used
      expect(source[:tokens]).to be < assembler.estimate_tokens('x' * 50_000)
    end
  end

  # ── Deduplication ──────────────────────────────────────────────────

  describe 'deduplication' do
    it 'collapses duplicate candidates to the highest-scoring source, placing it in one section only' do
      allow(metadata_store).to receive(:find).with('User').and_return(
        unit_data(identifier: 'User')
      )

      result = assembler.assemble(
        candidates: [
          candidate(identifier: 'User', score: 0.9, source: :vector),
          candidate(identifier: 'User', score: 0.7, source: :graph_expansion)
        ],
        classification: classification
      )

      # collapse_chunk_candidates keeps only the higher-scoring (:vector)
      # duplicate before section partitioning, so this unit can land in
      # exactly one section — never both primary and supporting.
      expect(result.sections).to eq(%i[primary])
      expect(result.sources.size).to eq(1)
      expect(result.sources.first[:identifier]).to eq('User')
    end
  end

  # ── Section ordering ───────────────────────────────────────────────

  describe 'section ordering' do
    it 'orders: structural, primary, supporting, framework' do
      allow(metadata_store).to receive(:find).with('Primary').and_return(
        unit_data(identifier: 'Primary', source_code: 'PRIMARY_CONTENT')
      )
      allow(metadata_store).to receive(:find).with('Expanded').and_return(
        unit_data(identifier: 'Expanded', source_code: 'EXPANDED_CONTENT')
      )
      allow(metadata_store).to receive(:find).with('Framework').and_return(
        unit_data(identifier: 'Framework', type: :rails_source, source_code: 'FRAMEWORK_CONTENT')
      )

      result = assembler.assemble(
        candidates: [
          candidate(identifier: 'Primary', score: 0.9, source: :vector),
          candidate(identifier: 'Expanded', score: 0.5, source: :graph_expansion),
          candidate(identifier: 'Framework', score: 0.7, source: :graph_expansion,
                    metadata: { type: 'rails_source' })
        ],
        classification: classification(framework_context: true),
        structural_context: 'STRUCTURAL_OVERVIEW'
      )

      expect(result.sections).to eq(%i[structural primary supporting framework])

      # Verify structural comes before primary
      structural_pos = result.context.index('STRUCTURAL_OVERVIEW')
      primary_pos = result.context.index('PRIMARY_CONTENT')
      expect(structural_pos).to be < primary_pos
    end
  end

  # ── Constants ──────────────────────────────────────────────────────

  describe 'constants' do
    it 'has default budget of 8000 tokens' do
      expect(described_class::DEFAULT_BUDGET).to eq(8000)
    end

    it 'reserves structural at 10% of the TOTAL budget' do
      expect(described_class::BUDGET_ALLOCATION[:structural]).to eq(0.10)
    end

    # primary/supporting/framework fractions apply to what's left AFTER
    # structural is carved out (see compute_section_budgets), so they sum
    # to 1.0 on their own — not combined with the structural fraction.
    it 'has framework-active allocation summing to 1.0 of the remaining budget' do
      expect(described_class::FRAMEWORK_ACTIVE_ALLOCATION.values.sum).to be_within(0.001).of(1.0)
    end

    it 'has framework-inactive allocation summing to 1.0 of the remaining budget' do
      expect(described_class::FRAMEWORK_INACTIVE_ALLOCATION.values.sum).to be_within(0.001).of(1.0)
    end

    it 'has minimum useful tokens threshold' do
      expect(described_class::MIN_USEFUL_TOKENS).to eq(200)
    end
  end

  # ── Chunked-identifier collapsing ─────────────────────────────────
  describe 'chunked identifier handling' do
    # Regression — the Indexer stores chunked units under +User#chunk_0+,
    # +User#chunk_1+, ... in the vector store but under +User+ in the
    # metadata store. Without normalisation, +find_batch+ misses every
    # chunked candidate and the context assembler drops them to nil.
    it 'looks up metadata under the base identifier for #chunk_N candidates' do
      allow(metadata_store).to receive(:find).with('BigService').and_return(
        unit_data(identifier: 'BigService', type: :service, file_path: 'app/services/big_service.rb')
      )

      result = assembler.assemble(
        candidates: [candidate(identifier: 'BigService#chunk_0', score: 0.9)],
        classification: classification
      )

      expect(result.context).to include('BigService')
      expect(result.sources.first[:identifier]).to eq('BigService')
    end

    it 'deduplicates multiple chunks of the same unit, keeping the highest score' do
      allow(metadata_store).to receive(:find).with('BigService').and_return(
        unit_data(identifier: 'BigService', type: :service, file_path: 'app/services/big_service.rb',
                  source_code: 'class BigService; end')
      )

      result = assembler.assemble(
        candidates: [
          candidate(identifier: 'BigService#chunk_0', score: 0.7),
          candidate(identifier: 'BigService#chunk_1', score: 0.9),
          candidate(identifier: 'BigService#chunk_2', score: 0.6)
        ],
        classification: classification
      )

      # Unit appears exactly once in context
      expect(result.context.scan('## BigService').size).to eq(1)
      # Source attribution preserves the highest score
      expect(result.sources.first[:score]).to eq(0.9)
    end

    it 'leaves unchunked identifiers unchanged' do
      allow(metadata_store).to receive(:find).with('User').and_return(
        unit_data(identifier: 'User', type: :model)
      )

      result = assembler.assemble(
        candidates: [candidate(identifier: 'User', score: 0.95)],
        classification: classification
      )

      expect(result.sources.first[:identifier]).to eq('User')
    end
  end

  describe 'error paths (D-3)' do
    it 'returns an empty-ish result when candidates is empty' do
      result = assembler.assemble(candidates: [], classification: classification)
      expect(result.sources).to eq([])
    end

    it 'treats a metadata miss as a skip, not a crash' do
      allow(metadata_store).to receive(:find).and_return(nil)
      allow(metadata_store).to receive(:find_batch) do |ids|
        ids.to_h { |id| [id, nil] }
      end

      expect do
        assembler.assemble(
          candidates: [candidate(identifier: 'NonexistentThing', score: 0.9)],
          classification: classification
        )
      end.not_to raise_error
    end

    it 'estimates tokens as 0 for nil and empty strings' do
      expect(assembler.send(:estimate_tokens, nil)).to eq(0)
      expect(assembler.send(:estimate_tokens, '')).to eq(0)
    end

    it 'uses the injected TokenCounter when present (exact counts)' do
      counter = instance_double(Woods::Embedding::TokenCounter, count: 17, chars_per_token: 1.2)
      tc_assembler = described_class.new(metadata_store: metadata_store, token_counter: counter)
      expect(tc_assembler.send(:estimate_tokens, 'some text')).to eq(17)
    end

    it 'falls back to chars/token heuristic when no TokenCounter is injected' do
      # 40 chars / 4.0 (default) = 10
      expect(assembler.send(:estimate_tokens, 'x' * 40)).to eq(10)
    end

    it 'truncates oversized text to roughly the byte budget' do
      text = 'z' * 10_000
      truncated = assembler.send(:truncate_to_budget, text, 100)
      expect(truncated.length).to be < text.length
      expect(truncated).to end_with('[truncated]')
    end
  end

  describe 'budget-aware packing' do
    let(:packed_assembler) do
      described_class.new(metadata_store: metadata_store, budget: 3800, budget_aware_packing: true)
    end

    [%w[Dense], %w[Small Dense]].each do |ids|
      it "counts the truncation marker and dense text in the final context for #{ids.join(' then ')}" do
        counter = instance_double(Woods::Embedding::TokenCounter, chars_per_token: 4.0)
        allow(counter).to receive(:count, &:size)
        packer = described_class.new(metadata_store: metadata_store, budget: 1200,
                                     token_counter: counter, budget_aware_packing: true)
        units = { 'Small' => unit_data(identifier: 'Small', source_code: 'a' * 50),
                  'Dense' => unit_data(identifier: 'Dense', source_code: 'b' * 10_000) }
        allow(metadata_store).to receive(:find_batch).and_return(units)
        candidates = ids.each_with_index.map { |id, i| candidate(identifier: id, score: 1.0 - (i * 0.1)) }

        result = packer.assemble(candidates: candidates, classification: classification)

        expect(result.sources.map { |source| source[:identifier] }).to eq(ids)
        expect(result.context).to end_with('[truncated]')
        expect(counter.count(result.context)).to be <= 1200
      end
    end

    it 'defaults budget_aware_packing? to false for legacy parity' do
      expect(assembler.budget_aware_packing?).to be(false)
      expect(packed_assembler.budget_aware_packing?).to be(true)
    end

    it 'skips oversized candidates past rank #1 to pack smaller complete units before truncating slack' do
      small_a = 'a' * 4_000   # ~1000 tokens
      huge_b  = 'b' * 20_000  # ~5000 tokens (overflows remaining ~2800)
      small_c = 'c' * 4_000   # ~1000 tokens (fits completely!)
      small_d = 'd' * 2_000   # ~500 tokens (fits completely!)

      units = {
        'SmallA' => unit_data(identifier: 'SmallA', source_code: small_a),
        'HugeB' => unit_data(identifier: 'HugeB', source_code: huge_b),
        'SmallC' => unit_data(identifier: 'SmallC', source_code: small_c),
        'SmallD' => unit_data(identifier: 'SmallD', source_code: small_d)
      }
      allow(metadata_store).to receive(:find_batch) { |ids| ids.to_h { |id| [id, units[id]] } }

      result = packed_assembler.assemble(
        candidates: [
          candidate(identifier: 'SmallA', score: 0.95),
          candidate(identifier: 'HugeB', score: 0.90),
          candidate(identifier: 'SmallC', score: 0.85),
          candidate(identifier: 'SmallD', score: 0.80)
        ],
        classification: classification,
        budget: 3800
      )

      complete_ids = result.sources.reject { |s| s[:truncated] }.map { |s| s[:identifier] }
      truncated_ids = result.sources.select { |s| s[:truncated] }.map { |s| s[:identifier] }

      expect(complete_ids).to eq(%w[SmallA SmallC SmallD])
      expect(truncated_ids).to eq(['HugeB'])
    end

    it 'protects rank #1 and caps its truncation share on tight budgets so smaller followers still fit' do
      huge_top = 'x' * 24_000 # ~6000 tokens
      small_next = 'y' * 1_600 # ~400 tokens

      units = {
        'HugeTop' => unit_data(identifier: 'HugeTop', source_code: huge_top),
        'SmallNext' => unit_data(identifier: 'SmallNext', source_code: small_next)
      }
      allow(metadata_store).to receive(:find_batch) { |ids| ids.to_h { |id| [id, units[id]] } }

      result = packed_assembler.assemble(
        candidates: [
          candidate(identifier: 'HugeTop', score: 0.99),
          candidate(identifier: 'SmallNext', score: 0.90)
        ],
        classification: classification,
        budget: 3800
      )

      expect(result.sources.map { |s| s[:identifier] }).to eq(%w[HugeTop SmallNext])
      expect(result.sources.first[:truncated]).to be(true)
      expect(result.sources.last[:truncated]).to be_nil
    end

    it 'gives rank #1 the full remaining budget when it is the only candidate' do
      huge_only = 'x' * 24_000
      allow(metadata_store).to receive(:find_batch).and_return(
        'HugeOnly' => unit_data(identifier: 'HugeOnly', source_code: huge_only)
      )

      result = packed_assembler.assemble(
        candidates: [candidate(identifier: 'HugeOnly', score: 0.99)],
        classification: classification,
        budget: 3800
      )

      expect(result.sources.size).to eq(1)
      expect(result.sources.first[:truncated]).to be(true)
      expect(result.sources.first[:tokens]).to be > 2800
    end

    it 'reserves section and unit separator tokens so packed context never exceeds the budget' do
      # Exact boundary units whose sum without "\n\n" separators would hit 3800
      # tokens exactly; reserving separators keeps final tokens_used <= 3800.
      unit_a = unit_data(identifier: 'UnitA', source_code: 'a' * 3_960)
      unit_b = unit_data(identifier: 'UnitB', source_code: 'b' * 20_000)
      unit_c = unit_data(identifier: 'UnitC', source_code: 'c' * 5_560)
      unit_d = unit_data(identifier: 'UnitD', source_code: 'd' * 5_560)
      units = { 'UnitA' => unit_a, 'UnitB' => unit_b, 'UnitC' => unit_c, 'UnitD' => unit_d }
      allow(metadata_store).to receive(:find_batch) { |ids| ids.to_h { |id| [id, units[id]] } }

      result = packed_assembler.assemble(
        candidates: [
          candidate(identifier: 'UnitA', score: 0.99),
          candidate(identifier: 'UnitB', score: 0.95),
          candidate(identifier: 'UnitC', score: 0.90),
          candidate(identifier: 'UnitD', score: 0.85)
        ],
        classification: classification,
        budget: 3800
      )

      expect(result.tokens_used).to be <= 3800

      with_structural = packed_assembler.assemble(
        candidates: [
          candidate(identifier: 'UnitA', score: 0.99),
          candidate(identifier: 'UnitC', score: 0.90),
          candidate(identifier: 'UnitD', score: 0.85)
        ],
        classification: classification,
        structural_context: 'Codebase: 4 units (4 models)',
        budget: 3800
      )

      expect(with_structural.tokens_used).to be <= 3800
    end
  end
end
