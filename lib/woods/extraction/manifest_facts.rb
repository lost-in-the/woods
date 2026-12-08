# frozen_string_literal: true

module Woods
  module Extraction
    # Ordered manifest data composed from facts already acquired by one run.
    #
    # This internal projection does not acquire runtime or filesystem facts.
    # Full and incremental callers select their authoritative counts and
    # configuration fingerprint before invoking it.
    class ManifestFacts
      # Build the existing manifest shape without normalizing supplied facts.
      #
      # @param counts [Hash{Symbol => Integer}] ordered extractor counts
      # @param total_chunks [Integer] authoritative chunk count for the run
      # @param provenance [Hash] resolved :git_sha and :git_branch facts
      # @param extraction_config [Hash, nil] current full or baseline incremental digests
      # @param git_enrichment [Hash] computed Git coverage and capture account
      # @param git_filter_available [Boolean] whether Git filtering is available
      # @param extracted_at [String] timestamp acquired by the caller
      # @param woods_version [String] Woods version for this run
      # @param woods_build [Hash] `woods_revision` and `woods_revision_dirty`
      #   of the writing build ({BuildIdentity#manifest_fields}); both nil for
      #   a released gem
      # @param root [String, nil] absolute application root the run indexed
      # @param rails_version [String] Rails version for this run
      # @param ruby_version [String] Ruby version for this run
      # @param gemfile_lock_sha [String, nil] caller-acquired lockfile digest
      # @param schema_sha [String, nil] caller-acquired schema digest
      # @param extractor_timings [Hash{String => Float}, nil] wall seconds per
      #   extractor family this run timed ({ExtractorTimings#to_h}); left out
      #   of the manifest when nil or empty, so a run that timed nothing
      #   publishes no key rather than `{}`
      # @param schema_readability [Hash, nil] whether the run could read the
      #   database schema ({SchemaReadability.build}); nil when the caller has
      #   none, as an incremental run over a baseline that predates it
      # @param jobs_runtime_digest [String, nil] digest of runtime facts read
      #   from loaded job classes ({Extractors::JobRuntimeFacts}); nil when
      #   `:jobs` was not extracted or unavailable
      # @return [Hash] new manifest container with the existing field order
      # Explicit value inputs mirror the manifest instead of sharing a run context.
      # rubocop:disable-next Metrics/ParameterLists
      def self.build(counts:, total_chunks:, provenance:, extraction_config:, git_enrichment:,
                     git_filter_available:, extracted_at:, woods_version:, rails_version:, ruby_version:,
                     gemfile_lock_sha:, schema_sha:, extractor_timings: nil, woods_build: {}, root: nil,
                     schema_readability: nil, jobs_runtime_digest: nil) # rubocop:disable Metrics/MethodLength
        manifest = {
          extracted_at: extracted_at,
          woods_version: woods_version,
          woods_revision: woods_build[:woods_revision], woods_revision_dirty: woods_build[:woods_revision_dirty],
          rails_version: rails_version,
          ruby_version: ruby_version,
          counts: counts,
          total_units: counts.values.sum,
          total_chunks: total_chunks,
          git_sha: provenance[:git_sha],
          git_branch: provenance[:git_branch],
          root: root,
          gemfile_lock_sha: gemfile_lock_sha,
          schema_sha: schema_sha
        }

        manifest[:extraction_config] = extraction_config if extraction_config
        manifest[:git_enrichment] = git_enrichment
        manifest[:schema_readability] = schema_readability if schema_readability
        manifest[:jobs_runtime_digest] = jobs_runtime_digest if jobs_runtime_digest
        manifest[:extractor_timings] = extractor_timings if extractor_timings && !extractor_timings.empty?
        manifest[:metadata] = { git_filter: 'unavailable' } unless git_filter_available
        manifest
      end
    end
  end
end
