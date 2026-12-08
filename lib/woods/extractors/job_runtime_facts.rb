# frozen_string_literal: true

require 'digest'
require 'json'
require_relative '../model_name_cache'
require_relative 'job_resilience'

module Woods
  module Extractors
    # Canonical digest of the runtime facts {JobExtractor} reads from loaded
    # Ruby classes (WDS-9).
    #
    # A Ruby edit outside `app/jobs` can change a job's runtime-derived output
    # only if it alters the set of discoverable job classes, a live job's
    # runtime metadata (superclass/inheritance edge, queue, queue adapter,
    # Sidekiq options, resilience handlers, around_perform callbacks, source
    # location, or generated job site/params), or the Active Record model name
    # set consulted by `scan_model_dependencies`. Computing this overlay in
    # memory lets incremental runs skip wholesale `:jobs` re-extraction when
    # the digest matches the published generation.
    module JobRuntimeFacts
      MANIFEST_KEY = 'jobs_runtime_digest'
      SCHEMA_VERSION = 1

      module_function

      # @param extractor [JobExtractor]
      # @param extra_identifiers [Enumerable<String>] published job identifiers
      #   whose loaded classes may carry runtime resilience even outside
      #   `discoverable_classes`
      # @param app_root [String] Rails.root.to_s
      # @return [String] hex SHA-256 digest
      def digest(extractor:, extra_identifiers: [], app_root: Rails.root.to_s)
        payload = {
          'version' => SCHEMA_VERSION,
          'models' => model_names,
          'classes' => live_classes(extractor, extra_identifiers).map do |klass|
            class_facts(extractor, klass, app_root)
          end
        }
        Digest::SHA256.hexdigest(JSON.generate(payload))
      end

      def live_classes(extractor, extra_identifiers)
        by_name = {}
        extractor.discoverable_classes.each do |klass|
          by_name[klass.name] = klass if klass.name
        end
        Array(extra_identifiers).each do |identifier|
          next if by_name.key?(identifier)

          klass = extractor.live_job_class(identifier)
          by_name[klass.name] = klass if klass&.name
        end
        by_name.keys.sort.map { |name| by_name[name] }
      end

      def class_facts(extractor, klass, app_root)
        facts = extractor.runtime_facts_for(klass, app_root: app_root)
        entry = {
          'name' => klass.name,
          'superclass' => klass.superclass&.name,
          'inheritance' => canonicalize(facts[:inheritance]),
          'job_type' => facts[:job_type]&.to_s,
          'queue' => facts[:queue],
          'queue_adapter' => facts[:queue_adapter],
          'sidekiq_options' => canonicalize(facts[:sidekiq_options]),
          'resilience' => runtime_resilience_facts(klass, app_root),
          'generated' => !facts[:site].nil?
        }
        if (site = facts[:site])
          entry.merge(
            'file_path' => normalize_path(site.file_path, app_root),
            'generated_by' => site.generated_by,
            'source_sha' => Digest::SHA256.hexdigest(site.source.to_s),
            'perform_params' => canonicalize(facts[:perform_params])
          )
        else
          entry.merge('file_path' => normalize_path(facts[:file_path], app_root))
        end
      end

      def runtime_resilience_facts(klass, app_root)
        return nil unless klass.respond_to?(:rescue_handlers)

        canonicalize(JobResilience.runtime(klass, root: app_root))
      end

      def model_names
        ModelNameCache.model_names.map(&:to_s).sort
      rescue StandardError
        []
      end

      def normalize_path(path, app_root)
        return nil unless path

        expanded = File.expand_path(path.to_s)
        prefix = "#{File.expand_path(app_root.to_s)}/"
        expanded.start_with?(prefix) ? expanded.delete_prefix(prefix) : expanded
      end

      def canonicalize(value)
        case value
        when Hash
          value.transform_keys(&:to_s).sort.to_h { |k, v| [k, canonicalize(v)] }
        when Array
          value.map { |item| canonicalize(item) }
        when Symbol
          value.to_s
        when Integer, Float, String, true, false, nil
          value
        else
          value.inspect
        end
      end
    end
  end
end
