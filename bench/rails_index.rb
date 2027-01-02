# frozen_string_literal: true

# BUNDLE_GEMFILE=gemfiles/rails_8.1.gemfile bundle exec ruby bench/rails_index.rb
# Run each revision in a fresh process. PROFILE=1 counts calls separately from
# normal timings. Only generated fixtures are read. No SQL text is emitted.
require_relative 'rails_index/fixture'
require_relative 'rails_index/footprint'
require_relative 'rails_index/relationships'

module RailsIndexBench
  module_function

  def profile(&block)
    sql = Hash.new(0)
    counts = Hash.new(0)
    subscription = ActiveSupport::Notifications.subscribe('sql.active_record') do |*args|
      payload = args.last
      sql[[payload[:connection]&.object_id, payload[:sql]]] += 1
    end
    paths = Set.new
    trace = call_counter(counts, paths)
    trace.enable(target_thread: nil, &block)
    counts.merge(source_paths: paths.size, sql_events: sql.values.sum, distinct_sql_per_connection: sql.size)
  ensure
    ActiveSupport::Notifications.unsubscribe(subscription) if subscription
  end

  def call_counter(counts, paths)
    TracePoint.new(:call, :c_call) do |event|
      case event.method_id
      when :parse
        counts[:prism_parses] += 1 if event.self.equal?(Prism)
      when :read, :read_contained
        next unless event.self.equal?(Woods::SourceFile)

        counts[:source_reads] += 1
        paths << event.binding.local_variable_get(:path).to_s
      when :reflect_on_all_associations, :process_action_callbacks, :callback_origin, :table_exists?
        counts[event.method_id] += 1
      end
    end
  end

  def measure(index, &block)
    cost(&block).merge(Footprint.sample(index))
  end

  def cost(&block)
    return profile(&block) if ENV['PROFILE'] == '1'

    GC.start
    before = GC.stat(:total_allocated_objects)
    seconds = Benchmark.realtime(&block)
    { seconds: seconds.round(5), allocations: GC.stat(:total_allocated_objects) - before }
  end

  def report(index)
    units = IndexComparison.unit_snapshot(index)
    graph = File.join(IndexComparison.payload_dir(index), 'dependency_graph.json')
    normalize_sources(units)
    flows = IndexComparison.flow_snapshot(index)
    raise 'no precomputed flows' if flows.empty?

    { units: units.size, graph: Digest::SHA256.file(graph).hexdigest,
      content: fingerprint(units), flows: fingerprint(flows) }
  end

  def normalize_sources(units)
    # Middleware source includes the temporary app path. Verify its original
    # hash before substituting the digest of the path-normalized source.
    units.each_value do |unit|
      source = unit.fetch('source_code').to_s
      next unless source.include?(Rails.root.to_s)

      raise 'invalid source hash' unless Digest::SHA256.hexdigest(source) == unit.fetch('source_hash')

      unit['source_hash'] = Digest::SHA256.hexdigest(source.gsub(Rails.root.to_s, '<root>'))
    end
  end

  def fingerprint(value)
    Digest::SHA256.hexdigest(JSON.generate(value).gsub(Rails.root.to_s, '<root>'))
  end

  def run(dir, count)
    RailsIndexFixture.boot(dir, count)
    index = File.join(dir, 'index')
    full = measure(index) { Woods::Extractor.new(output_dir: index).extract_all }
    original = report(index)
    path = 'app/models/post.rb'
    File.open(Rails.root.join(path), 'a') { |file| file.puts '# edited' }
    edit = measure(index) { Woods::Extractor.new(output_dir: index).extract_changed([path]) }
    verify(index, dir)
    puts JSON.generate(environment(count).merge(full: full, edit: edit,
                                                original: original, updated: report(index),
                                                relationships: Relationships.new(index).verify(count)))
  end

  def environment(count)
    source = Woods::Extractor.instance_method(:extract_all).source_location.first
    checkout = File.exist?(File.expand_path('../../.git', File.dirname(source)))
    { rails: Rails.version, ruby: RUBY_VERSION, count: count, concurrent: Woods.configuration.concurrent_extraction,
      extractor: source, checkout: checkout }
  end

  def verify(index, dir)
    fresh = File.join(dir, 'fresh')
    Woods::Extractor.new(output_dir: fresh).extract_all
    raise 'incremental drift' unless IndexComparison.differences(index, fresh).empty?
  end
end

count = Integer(ENV.fetch('MODELS', '10'))
raise ArgumentError, 'MODELS must be positive' unless count.positive?

Dir.mktmpdir { |dir| RailsIndexBench.run(dir, count) }
