# frozen_string_literal: true

# Compare revisions with the same driver, e.g. bundle exec ruby -Ilib bench/js_imports.rb
# Replace -Ilib with -I/path/to/archived/lib for a baseline. Compare sha256
# before timing. This measures warm module extraction, excluding Rails boot,
# fixture creation, initial parsing, serialization and the separate call probe.
require 'benchmark'
require 'tmpdir'
require 'fileutils'
require 'json'
require 'digest'
require 'woods'
require 'woods/extracted_unit'
require 'woods/extractors/js_module_extractor'

# Only Rails.root is required by the standalone extractor.
module Rails
  def self.root
    @root
  end

  def self.root=(path)
    @root = path
  end
end

count = Integer(ENV.fetch('MODULES', '500'))
raise ArgumentError, 'MODULES must be positive' unless count.positive?

def write_modules(root, count)
  directory = File.join(root, 'app/javascript')
  FileUtils.mkdir_p(File.join(directory, 'shared'))
  File.write(File.join(directory, 'shared/index.ts'), 'export default 1')
  count.times do |i|
    File.write(File.join(directory, "item#{i}.ts"), <<~JS)
      import "./item#{(i + 1) % count}"
      import "./item#{(i + 1) % count}.js"
      import "./item#{i}.ts"
      import "./shared"
      import "@/shared/index"
      import "missing-package"
    JS
  end
end

Dir.mktmpdir do |root|
  Rails.root = root
  write_modules(root, count)
  extractor = Woods::Extractors::JsModuleExtractor
  probe = extractor.new
  calls = 0
  trace = TracePoint.new(:call) do |event|
    calls += 1 if event.method_id == :resolved_imports && event.defined_class == Woods::Extractors::JsModuleRegistry
  end
  trace.enable { probe.extract_all }
  GC.start
  units = nil
  allocated = GC.stat(:total_allocated_objects)
  seconds = Benchmark.realtime { units = extractor.new.extract_all }
  allocated = GC.stat(:total_allocated_objects) - allocated
  raise 'missing module' unless units.size == count + 1

  rows = units.map { |unit| [unit.identifier, unit.metadata, unit.dependencies] }
  imports = units.sum { |unit| unit.metadata.fetch(:imports).size }
  raise 'unexpected import count' unless imports == count * 6

  puts JSON.generate(units: units.size, imports: imports, resolution_calls: calls,
                     sha256: Digest::SHA256.hexdigest(JSON.generate(rows)),
                     seconds: seconds.round(5), allocations: allocated,
                     extractor: extractor.instance_method(:extract_all).source_location.first)
end
