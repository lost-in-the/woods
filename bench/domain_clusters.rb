# frozen_string_literal: true

# Run with bundle exec ruby -Ilib bench/domain_clusters.rb [namespace_count] [units_per_namespace]
# Compare the digest across revisions on the same Ruby. Each phase starts with a fresh graph.
require 'benchmark'
require 'digest'
require 'json'
require 'woods/extracted_unit'
require 'woods/dependency_graph'
require 'woods/graph_analyzer'

def build_domains(count, width)
  graph = Woods::DependencyGraph.new
  count.times do |index|
    width.times do |member|
      name = "Domain#{index}::Service#{member}"
      unit = Woods::ExtractedUnit.new(type: :service, identifier: name, file_path: "/app/services/#{name}.rb")
      # A chain of connected namespaces plus isolated namespaces with no merge target.
      if index.positive? && (index % 5) > 1
        unit.dependencies = [{ target: "Domain#{index - 1}::Service#{member}", via: :code_reference }]
      end
      graph.register(unit)
    end
  end
  graph
end

count = Integer(ARGV.fetch(0, 1000))
width = Integer(ARGV.fetch(1, 1))
raise ArgumentError, 'expected positive sizes' unless count.positive? && width.positive?

puts "#{RUBY_DESCRIPTION}, #{count} namespaces x #{width} units"
%i[analyze domain_clusters].each do |phase|
  analyzer = Woods::GraphAnalyzer.new(build_domains(count, width))
  result = nil
  GC.start
  before = GC.stat(:total_allocated_objects)
  seconds = Benchmark.realtime { result = analyzer.public_send(phase) }
  allocations = GC.stat(:total_allocated_objects) - before
  digest = Digest::SHA256.hexdigest(JSON.generate(result))
  puts "#{phase} #{seconds.round(5)}s #{allocations} allocations sha256=#{digest}"
end
