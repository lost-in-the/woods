# frozen_string_literal: true

# bundle exec ruby -Ilib bench/js_registry.rb [controller_count]
# Include construction so the cost of indexing registrations is visible.
require 'benchmark'
require 'digest'
require 'woods'
require 'woods/extractors/js_module_registry'

count = Integer(ARGV.fetch(0, 1000))
raise ArgumentError, 'expected a positive controller count' unless count.positive?

sources = {}
entry = +''
count.times do |index|
  sources["app/javascript/controllers/item_#{index}_controller.ts"] = 'export default class {}'
  entry << "import Item#{index} from './controllers/item_#{index}_controller'\n"
  entry << "application.register('widget-#{index}', Item#{index})\n"
end
sources['app/javascript/application.js'] = entry

GC.start
before = GC.stat(:total_allocated_objects)
report = nil
seconds = Benchmark.realtime do
  registry = Woods::Extractors::JsModuleRegistry.build(sources)
  report = registry.paths.map do |path|
    [path, registry.kind(path), registry.registered_names(path), registry.registrations_in(path)]
  end
end
allocations = GC.stat(:total_allocated_objects) - before
raise 'missing registrations' unless report.sum { |row| row.last.size } == count

puts "#{RUBY_DESCRIPTION} | #{count} controllers | #{seconds.round(5)}s | #{allocations} allocations"
puts "sha256=#{Digest::SHA256.hexdigest(JSON.generate(report))}"
