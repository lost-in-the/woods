# frozen_string_literal: true

require 'spec_helper'
require 'woods/dependency_graph'
require 'woods/extracted_unit'

RSpec.describe Woods::DependencyGraph, 'PageRank preservation across unchanged re-registrations (WDS-158)' do
  def build_unit(identifier, type: :model, dependencies: [], file_path: nil)
    unit = Woods::ExtractedUnit.new(
      type: type,
      identifier: identifier,
      file_path: file_path || "/app/app/models/#{identifier.downcase}.rb"
    )
    unit.dependencies = dependencies
    unit
  end

  def populated_graph
    graph = described_class.new
    graph.register(build_unit('Account'))
    graph.register(build_unit('Invoice', dependencies: [{ type: :model, target: 'Account', via: :belongs_to }]))
    graph.register(build_unit('Guide', type: :doc, file_path: '/app/docs/guide.md',
                                       dependencies: [{ type: :model, target: 'Account', via: :doc_reference }]))
    graph
  end

  it 'keeps memoized PageRank and structural PageRank when re-registering an existing unit with unchanged edges' do
    graph = populated_graph
    baseline = graph.pagerank
    structural_baseline = graph.structural_graph.pagerank

    expect(graph).not_to receive(:compute_pagerank)
    graph.register(build_unit('Invoice', dependencies: [{ type: :model, target: 'Account', via: :belongs_to }]))

    expect(graph.pagerank).to eq(baseline)
    expect(graph.structural_graph.pagerank).to eq(structural_baseline)
  end

  it 'keeps PageRank when only the via label changes without changing target multiplicity' do
    graph = populated_graph
    baseline = graph.pagerank

    expect(graph).not_to receive(:compute_pagerank)
    graph.register(build_unit('Invoice', dependencies: [{ type: :model, target: 'Account', via: :code_reference }]))

    expect(graph.pagerank).to eq(baseline)
  end

  it 'invalidates PageRank when edge multiplicity to the same target changes' do
    graph = populated_graph
    baseline = graph.pagerank

    graph.register(build_unit('Invoice', dependencies: [
                                { type: :model, target: 'Account', via: :belongs_to },
                                { type: :model, target: 'Account', via: :code_reference }
                              ]))

    recomputed = graph.pagerank
    expect(recomputed.keys).to match_array(baseline.keys)
    # Verify a fresh graph matches the recomputed score
    fresh = described_class.new
    fresh.register(build_unit('Account'))
    fresh.register(build_unit('Invoice', dependencies: [
                                { type: :model, target: 'Account', via: :belongs_to },
                                { type: :model, target: 'Account', via: :code_reference }
                              ]))
    fresh.register(build_unit('Guide', type: :doc, file_path: '/app/docs/guide.md',
                                       dependencies: [{ type: :model, target: 'Account', via: :doc_reference }]))
    expect(recomputed).to eq(fresh.pagerank)
  end

  it 'invalidates PageRank when an edge target is added or removed, or a new node is registered' do
    graph = populated_graph
    baseline = graph.pagerank

    graph.register(build_unit('Payment', dependencies: [{ type: :model, target: 'Invoice', via: :belongs_to }]))
    expect(graph.pagerank.keys).to include('Payment')
    expect(graph.pagerank['Account']).not_to eq(baseline['Account'])

    before_drop = graph.pagerank
    graph.register(build_unit('Payment', dependencies: []))
    expect(graph.pagerank['Invoice']).not_to eq(before_drop['Invoice'])
  end
end
