# frozen_string_literal: true

module RailsIndexBench
  # Sample outside the measured interval. VmHWM covers the process so far,
  # including boot and any earlier extraction in this process.
  module Footprint
    module_function

    def sample(index)
      payload = IndexComparison.payload_dir(index)
      files = Dir[File.join(payload, '**', '*')].select { |path| File.file?(path) }
      reader = Woods::MCP::IndexReader.new(index)
      post = reader.find_unit('Post', type: 'model') || raise('missing Post')
      result = { payload_bytes: files.sum { |path| File.size(path) }, post_json_bytes: JSON.generate(post).bytesize }
      result.merge!(timings(payload)) unless ENV['PROFILE'] == '1'
      peak = peak_rss
      result[:process_peak_kib] = peak if peak
      result
    end

    def timings(payload)
      manifest = JSON.parse(File.read(File.join(payload, 'manifest.json')))
      manifest.fetch('extractor_timings').slice('models', 'controllers', 'database_tables', 'caching')
              .transform_keys { |family| "#{family}_seconds" }
    end

    def peak_rss
      line = File.foreach('/proc/self/status').find { |row| row.start_with?('VmHWM:') }
      line.split.fetch(1).to_i if line
    rescue SystemCallError
      nil
    end
  end
end
