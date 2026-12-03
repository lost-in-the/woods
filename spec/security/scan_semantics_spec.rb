# frozen_string_literal: true

require 'spec_helper'
require 'woods/chunking/semantic_chunker'
require 'woods/ruby_analyzer/trace_enricher'
require 'woods/retrieval/query_classifier'
require 'woods/retrieval/source_evidence'
require 'woods/extractors/reference_patterns'
require 'woods/extractors/form_action_scan'

RSpec.describe 'Source and retrieval scan semantics' do
  it 'resolves a route helper and namespaced dependencies after multibyte text' do
    source = "é form_with(url: carts_path) do |form|\n 🚚 Billing::ChargeService.call"
    expect(Woods::Extractors::FormActionScan.route_helpers(source, stop: /%/)).to eq([%w[carts path]])
    expect(Woods::Extractors::ReferencePatterns.service_references(source)).to eq(['Billing::ChargeService'])
  end

  it 'recognizes framework questions and recurring jobs on the same line' do
    classifier = Woods::Retrieval::QueryClassifier
    framework = classifier::INTENT_PATTERNS.fetch(:framework)
    recurring = classifier::TARGET_PATTERNS.fetch(:scheduled_job)
    expect(framework).to match('How do Rails callbacks work?')
    expect(framework).not_to match("Rails callbacks\nwork")
    expect(recurring).to match('solid queue jobs that recur')
    expect(recurring).not_to match("solid queue jobs\nrecur")
  end

  it 'splits trace identifiers at the first separator with nonempty sides' do
    trace = Woods::RubyAnalyzer::TraceEnricher
    expect(trace.send(:parse_identifier, 'Dépot#ship.now')).to eq(['Dépot', 'ship.now', 'instance'])
    expect(trace.send(:parse_identifier, 'Dépot.')).to be_nil
    expect(trace.send(:parse_identifier, "Dépot.ship\n")).to be_nil
  end

  it 'accepts block arguments and a trailing comment at a chunk boundary' do
    pattern = Woods::Chunking::LineDepthTracking::DO_BLOCK_PATTERN
    expect(pattern).to match('line_items.each do |item| # one shipment')
    expect(pattern).not_to match('line_items.each do |item| dispatch(item)')
  end

  it 'uses byte offsets from the first header through the nearest concern footer' do
    header = "# │ Included from: Shippable │\n"
    footer = '# ─ End Shippable ─'
    prefix = "# Dépot\n"
    block = "#{header}#{header}#{footer}"
    unit = { identifier: 'Cart', type: 'model', source_code: "#{prefix}#{block}\n#{footer}\n",
             metadata: { inlined_concerns: ['Shippable'] } }
    evidence = Woods::Retrieval::SourceEvidence.new(unit: unit)
    span = evidence.send(:concern_spans).fetch(0)
    expect([span.start_byte, span.end_byte]).to eq([prefix.bytesize, prefix.bytesize + block.bytesize])
  end
end
