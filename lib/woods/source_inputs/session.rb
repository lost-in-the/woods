# frozen_string_literal: true

require_relative '../source_contributors'

require 'set'
require 'woods/source_inputs/scanner'
require 'woods/source_inputs/manifest'
require 'woods/source_inputs/handoff'
require 'woods/source_inputs/consumer_errors'
require 'woods/source_inputs/stable_reader'
require 'woods/index_file'
require 'woods/extraction/inode_cache'

module Woods
  module SourceInputs
    # Records successful consumers, never merely paths found by a final scan.
    # An incremental run starts from the preceding generation's scope ledger.
    class Session # rubocop:disable Metrics/ClassLength -- per-run consumer ledger and publication coverage
      MAX_ERRORS = 30
      # Wall clock the publication recheck may spend per visited file and per
      # hashed byte of the capture it repeats, on top of the scanner default.
      RECHECK_SECONDS_PER_FILE = 0.05
      RECHECK_SECONDS_PER_BYTE = 1.0 / (4 * 1024 * 1024)
      # The scaled budget never drops below the scanner default (small trees
      # are unchanged) and never exceeds this ceiling: at the file and byte
      # caps the scaling alone would wait ten minutes on a stuck scan.
      RECHECK_SECONDS_MAX = 120.0
      # Each budget stop the capture can record, with the limit and unit of the cap behind it.
      CAPTURE_CAPS = { 'scan_time_budget' => [:max_seconds, 'second'], 'scan_file_budget' => [:max_files, 'file'],
                       'scan_byte_budget' => [:max_bytes, 'byte'] }.freeze

      RACY_STAMP_WINDOW_SECONDS = 1
      @process_stamps = {}
      @process_stamps_lock = Mutex.new
      @baseline_cache = Woods::Extraction::InodeCache.new(max_entries: 8)

      class << self
        # Process-local verified `(dev, ino, size, mtime, ctime) => hmac` cache
        # keyed by `(root, key_id)`. Reusing these stamps across runs in the
        # same process (watch daemon, consecutive incremental calls) avoids
        # re-opening and re-hashing untouched files while producing identical
        # raw-byte HMAC-SHA256 identities. Files modified within the last second
        # are excluded (Git's racy-index rule) so same-tick/same-size edits on
        # coarse-timestamp filesystems can never collide.
        def process_known_stamps(root, key_id)
          @process_stamps_lock.synchronize do
            @process_stamps[[root, key_id]] || {}
          end
        end

        def record_process_stamps(root, key_id, stamps, files, now: Time.now.to_r)
          return if stamps.nil? || files.nil? || stamps.empty?

          paired = pair_stamps_with_identities(stamps, files, now: now)
          store_process_stamps([root, key_id], paired)
        end

        def pair_stamps_with_identities(stamps, files, now: Time.now.to_r)
          cutoff = now - RACY_STAMP_WINDOW_SECONDS
          stamps.each_with_object({}) do |(path, st), out|
            identity = files[path]
            next unless identity && stamp_settled?(st, cutoff)

            out[path] = [st, identity]
          end
        end

        def stamp_settled?(stamp, cutoff)
          stamp.is_a?(Array) && stamp.size >= 5 && stamp[3] < cutoff && stamp[4] < cutoff
        end

        attr_reader :baseline_cache

        def record_written_baseline(path, manifest)
          stat = File.lstat(path)
          @baseline_cache.store(stat, manifest, freeze: false) if stat.file?
        rescue SystemCallError
          nil
        end

        def store_process_stamps(cache_key, paired)
          @process_stamps_lock.synchronize do
            @process_stamps.clear if @process_stamps.size >= 8 && !@process_stamps.key?(cache_key)
            @process_stamps[cache_key] = paired
          end
        end
      end

      def initialize(root:, output_dir:, baseline_path:, operation:)
        @root = SourcePathEncoding.expand(root)
        @output = SourcePathEncoding.expand(output_dir)
        @operation = operation.to_s
        @errors = []
        @unverified = []
        @capture_unavailable = Handoff.unavailable_evidence
        @baseline = read_baseline(baseline_path)
        @rules = Scopes.new(extra_roots: declared_roots)
        capture_initial_snapshot
      end

      # Read original captured bytes, without certifying runtime consumption.
      #
      # @param path [String] root-relative or absolute application source path
      # @param limits [Hash] StableReader byte/time budget overrides
      # @return [Hash] original source bytes, relative path and captured HMAC
      # @raise [StableReader::Error] when source cannot be read as captured
      def read_source(path, **limits)
        raise StableReader::Error, 'source_identity_unavailable' unless @key

        identity = source_identity(path)
        raise StableReader::Error, 'uncaptured_source_path' unless identity

        (@stable_reader ||= StableReader.new(root: @root, key: @key)).read(path, identity: identity, **limits)
      end

      # Internal config for forked workers performing identical StableReader
      # verification against this session's captured HMACs.
      def fork_reader_config
        return nil unless @key

        { root: @root, key: @key }
      end

      # Whether +path+ was captured in this process (not via pre-boot handoff),
      # had a settled timestamp outside the racy window with no symlinked
      # directories, and still has the exact same inode/size/mtime/ctime on disk.
      def verified_unchanged_since_capture?(path)
        return false unless @capture_stamps && @capture_directory_links_empty && @capture_time_r

        relative = relative_path(path)
        return false unless relative

        captured = @capture_stamps[relative]
        return false unless captured && self.class.stamp_settled?(captured, @capture_time_r - RACY_STAMP_WINDOW_SECONDS)

        current_regular_stamp(File.join(@root, relative)) == captured
      end

      # @param path [String] root-relative or absolute application source path
      # @return [String, nil] captured private HMAC, never a public raw content hash
      def source_identity(path)
        @snapshot.fetch('files')[relative_path(path)]&.dup&.freeze
      end

      # Why an incomplete capture holds no identity for a path a reader requires.
      #
      # @param path [String] root-relative or absolute application source path
      # @return [String, nil] the budget cap that stopped the capture, else its
      #   recorded errors (this path's first); nil when the capture completed
      def capture_gap(path)
        return nil if @snapshot['complete']

        errors = @snapshot.fetch('errors')
        budget = errors.find { |error| CAPTURE_CAPS.key?(error['reason']) }
        return capture_cap(budget['reason']) if budget

        described = path_errors_first(errors, path).first(3).map do |error|
          error['path'] ? "#{error['reason']} (#{error['path']})" : error['reason']
        end
        described.empty? ? nil : described.join('; ')
      end

      # A fresh read cannot establish which bytes produced retained runtime facts.
      # This checks only explicit unit consumption against this session's capture.
      #
      # @param key [String, Symbol] extractor ledger key
      # @param path [String] root-relative or absolute application source path
      # @return [Boolean] whether that unit consumer acknowledged captured bytes
      def consumed_source?(key, path)
        identity = source_identity(path)
        !identity.nil? && @identities.fetch("unit:#{key}", {})[relative_path(path)] == identity
      end

      # An oversized baseline can omit the comparison ledger while retaining a
      # cryptographic binding to consumed reference evidence in the same payload.
      # The caller must still prove exact typed ownership and unchanged HMACs.
      def trusted_reference_baseline?(cache)
        return false unless cache && compatible_baseline? && @baseline.unavailable?

        expected = @baseline.data['reference_cache_sha256']
        expected && expected == Digest::SHA256.hexdigest(JSON.generate(cache))
      end

      def consume_file(key, path)
        consume_path("file:#{key}", path)
        consume_path("unit:#{key}", path) if @identities.fetch("unit:#{key}", {}).key?(relative_path(path))
      end

      def consume_unit(key, path)
        consume_path("unit:#{key}", path)
      end

      def consume_deleted(path) # rubocop:disable Metrics/CyclomaticComplexity -- deletion preserves boot provenance
        relative = relative_path(path)
        return if relative.nil? || @snapshot.fetch('files').key?(relative)

        @rules.for_path(relative).each { |scope| @identities[scope]&.delete(relative) unless scope == 'boot' }
        @identities.each { |scope, paths| paths.delete(relative) if scope.start_with?('unit:') }
      end

      def consume_extractor(key, units)
        ["file:#{key}", "whole:#{key}"].each { |scope| replace_scope(scope) }
        @identities["unit:#{key}"] = {}
        Array(units).each { |unit| SourceContributors.paths(unit).each { |path| consume_unit(key, path) } }
      end

      # Captured paths a consumer scope's rule matches in this run's tree.
      #
      # @param scope [String] for example `file:rake_tasks` or `whole:test_mappings`
      # @return [Array<String>] root-relative paths, empty without a capture
      def scope_paths(scope)
        @snapshot.fetch('scope_paths').fetch(scope, [])
      end

      # Captured paths a scope's rule matches that the scope does not record yet.
      #
      # @param scope [String]
      # @return [Array<String>]
      def unrecorded_paths(scope)
        recorded = @identities.fetch(scope, {})
        scope_paths(scope).reject { |path| recorded.key?(path) }
      end

      # Record in a whole-app family's scope the captured paths its rule now
      # matches and the scope lacks, without re-running the family. Only for a
      # family whose output the caller has proved unchanged: recording an
      # input claims the published units are what those bytes produce. Paths
      # already recorded keep their identity, so an edit still reads as changed.
      #
      # @param key [Symbol, String] extractor key of the family
      # @return [void]
      def adopt_new_paths(key)
        scope = "whole:#{key}"
        unrecorded_paths(scope).each do |path|
          record_identity(scope, path, @snapshot.fetch('files').fetch(path))
        end
      end

      def unverified(scope)
        @unverified << scope.to_s
      end

      def full_units(results, consumers: {})
        results.each do |key, units|
          if ConsumerErrors.failed?(consumers[key])
            unverified("extractor:#{key}")
            # ModelExtractor's per-model rescue returns nil. Every returned
            # model crossed that boundary successfully, even if a sibling did
            # not. Other extractors may return partial results after a rescue.
            if key == :models
              Array(units).each do |unit|
                SourceContributors.paths(unit).each do |path|
                  consume_unit(key, path)
                end
              end
            end
          else
            consume_extractor(key, units)
          end
        end
      end

      def finish(generation:, eager_load_complete:)
        verify_stability
        verify_loaded_source_coverage
        if @operation != 'full'
          preserve_baseline_coverage
          # Fresh discovery is not proof that every retained runtime fact was
          # serialized again. Keep this limitation explicit even when bytes match.
          @unverified << 'runtime_consumption' if runtime_inputs_changed?
          replace_scope('runtime') if @verified_boot && eager_load_complete
        end
        @unverified << 'incomplete_eager_load' unless eager_load_complete
        Manifest.build(snapshot: @snapshot, scopes: @identities, boot_verified: verified_coverage?,
                       generation: generation, errors: @errors, unverified_scopes: @unverified,
                       comparison_complete: comparison_complete?,
                       unavailable: unavailable_evidence)
      end

      private

      def record_error(error)
        # Bound path samples independently so noisy unit diagnostics cannot
        # hide a later instability reason or its watcher catch-up paths.
        count = @errors.count { |existing| existing['reason'] == error['reason'] }
        @errors << error if count < MAX_ERRORS && !@errors.include?(error)
      end

      # Both capture sites scan with these limits.
      def capture_cap(reason)
        key, unit = CAPTURE_CAPS.fetch(reason)
        limit = Scanner::DEFAULT_LIMITS.merge(max_seconds: Scanner::CAPTURE_SECONDS).fetch(key)
        "#{reason} (#{limit}-#{unit} cap)"
      end

      def path_errors_first(errors, path)
        relative = relative_path(path)
        own = errors.select { |error| error['path'] && error['path'] == relative }
        own.empty? ? errors : own
      end

      def unavailable_evidence
        @capture_unavailable || (@baseline.data['unavailable'] if @operation != 'full' && @baseline&.unavailable?)
      end

      def comparison_complete?
        @operation == 'full' || !!(compatible_baseline? && @baseline.comparison_complete?)
      end

      def declared_roots
        roots = Handoff.extra_roots
        roots.empty? && @baseline ? @baseline.data.fetch('extra_roots') : roots
      end

      def read_baseline(path)
        return nil if path.nil? || !File.file?(path)

        IndexFile.open_file(path, File::RDONLY) do |file|
          st = file.stat
          raise Manifest::Invalid, 'source_manifest_too_large' if st.size > Manifest::MAX_BYTES

          cached = self.class.baseline_cache.fetch(st)
          return cached if cached

          manifest = Manifest.parse(file.read(Manifest::MAX_BYTES + 1))
          self.class.baseline_cache.store(st, manifest, freeze: false)
        end
      rescue Manifest::Invalid, SystemCallError, IOError
        record_error('reason' => 'invalid_source_baseline') unless @operation == 'full'
        nil
      end

      def initial_identities
        return snapshot_identities if @operation == 'full'
        return @baseline.expanded if compatible_baseline?

        record_error('reason' => 'missing_or_incompatible_source_baseline')
        {}
      end

      def compatible_baseline?
        @baseline && @baseline.data['key_id'] == @snapshot['key_id'] &&
          @baseline.data['rules'] == @snapshot['rules'] && @baseline.data['root'] == @root
      end

      def snapshot_identities
        @snapshot.fetch('scope_paths').transform_values do |paths|
          paths.to_h { |path| [path, @snapshot.fetch('files').fetch(path)] }
        end
      end

      def consume_path(scope, path)
        relative = relative_path(path)
        return if relative.nil?

        identity = @snapshot.fetch('files')[relative]
        if identity
          record_identity(scope, relative, identity)
        elsif File.exist?(File.join(@root, relative))
          record_error('reason' => 'uncaptured_source_path', 'path' => relative)
        else
          @identities[scope]&.delete(relative)
        end
      end

      # A consumer proving the bytes also proves the declared capture scope
      # that lists them; a full run rebuilds that scope wholesale, and an
      # incremental run used to leave the baseline identity in it (F15).
      def record_identity(scope, relative, identity)
        (@identities[scope] ||= {})[relative] = identity
        (@identities['declared'] ||= {})[relative] = identity if declared_path?(relative)
      end

      def declared_path?(relative)
        @rules.extra_roots.any? { |root| relative.start_with?("#{root}/") }
      end

      # Memoized per spelling: every consumed unit asks for its paths several
      # times, and the gem-root comparison behind each answer is linear in
      # the bundle. The root, declared roots and installed gems are fixed for
      # the session. An undecodable path is not memoized, so each use still
      # records its error.
      def relative_path(path)
        return nil if path.nil? || path.to_s.empty?

        memo = (@relative_paths ||= {})
        key = path.to_s
        return memo[key] if memo.key?(key)

        decoded = SourcePathEncoding.utf8(path)
        unless decoded
          record_error('reason' => 'undecodable_source_path', 'path' => SourcePathEncoding.diagnostic(path))
          return nil
        end

        memo[key.dup.freeze] = application_source_path(File.expand_path(decoded, @root))&.freeze
      end

      def application_source_path(absolute)
        # Installed gem/framework source is outside application-source coverage.
        return nil unless absolute.start_with?("#{@root}/")

        relative = absolute.delete_prefix("#{@root}/")
        return relative if @rules.extra_roots.any? { |root| relative.start_with?("#{root}/") }
        return nil if installed_gem_roots.any? { |root| absolute.start_with?("#{root}/") }

        relative
      end

      # A vendor-shaped path alone is not ownership evidence. Local path gems
      # have their gemspec in the checkout, not in an installation's metadata.
      def installed_gem_roots
        @installed_gem_roots ||= Gem.loaded_specs.values.filter_map { |spec| installed_gem_root(spec) }
      end

      def installed_gem_root(spec)
        return unless spec.loaded_from && File.file?(spec.loaded_from)

        base = File.expand_path(spec.base_dir)
        path = File.expand_path(spec.full_gem_path)
        return path if installed_git_gem?(spec, path)
        return unless File.expand_path(spec.loaded_from).start_with?("#{base}/specifications/") &&
                      path.start_with?("#{base}/gems/") && File.directory?(path)

        path
      end

      # Bundler git installations keep their gemspec beside the source rather
      # than in RubyGems' specifications directory. A local override remains
      # application source even when it retains a Git source object.
      def installed_git_gem?(spec, path)
        return false unless defined?(Bundler::Source::Git) && spec.respond_to?(:source)

        source = spec.source
        return false unless source.is_a?(Bundler::Source::Git) && !source.local?

        installed = File.expand_path(source.path.to_s)
        within_installed_source?(path, installed) &&
          File.expand_path(spec.loaded_from).start_with?("#{path}/") && File.directory?(path)
      end

      def within_installed_source?(path, installed)
        path == installed || path.start_with?("#{installed}/")
      end

      def replace_scope(scope)
        paths = @snapshot.fetch('scope_paths').fetch(scope, [])
        @identities[scope] = paths.to_h { |path| [path, @snapshot.fetch('files').fetch(path)] }
      end

      def runtime_inputs_changed?
        return true unless compatible_baseline?

        before = @baseline.expanded.fetch('runtime', {})
        now = snapshot_identities.fetch('runtime', {})
        before != now
      end

      def verified_coverage?
        return @verified_boot if @operation == 'full'

        !!(@verified_boot && compatible_baseline? && @baseline.data['boot_verified'])
      end

      def preserve_baseline_coverage
        return unless @baseline

        @baseline.data.fetch('errors').each { |error| record_error(error) }
        @unverified.concat(@baseline.data.fetch('unverified_scopes'))
        record_error('reason' => 'incomplete_source_baseline') unless @baseline.data['complete']
      end

      def verify_stability
        return unless @key

        after = scan(max_seconds: recheck_seconds, known: known_identities)
        after.fetch('errors').each { |error| record_error(error) }
        changed_paths(after).first(MAX_ERRORS).each do |path|
          record_error('reason' => 'source_changed_during_extraction', 'path' => path)
        end
      end

      def changed_paths(after)
        before_files = @snapshot.fetch('files')
        after_files = after.fetch('files')
        changed = (before_files.keys & after_files.keys).reject { |path| before_files[path] == after_files[path] }
        changed.concat(after_files.keys - before_files.keys) if @snapshot['complete']
        changed.concat(before_files.keys - after_files.keys) if after['complete']
        changed
      end

      # A custom loader can consume Ruby outside the standard dispatch roots.
      # Loaded-feature evidence can disprove coverage, never expand a capture
      # after boot and retroactively claim those bytes were consumed.
      def verify_loaded_source_coverage
        paths = $LOADED_FEATURES.filter_map do |path|
          # Ruby 3 also lists built-in pseudo features, such as thread.rb.
          next unless path.start_with?('/') || File.file?(File.expand_path(path, @root))

          relative_path(path)
        end.uniq
        files = @snapshot.fetch('files')
        missing = paths.reject { |path| files.key?(path) }
        missing.first(30).each do |path|
          record_error('reason' => 'loaded_source_outside_coverage', 'path' => path)
        end
      end

      def capture_initial_snapshot
        @key = PrivateKey.new(output_dir: @output, create: true)
        handoff = Handoff.read(root: @root, output_dir: @output, operation: @operation, rules: @rules.fingerprint,
                               key_id: @key.identifier)
        @snapshot = handoff || scan(max_seconds: Scanner::CAPTURE_SECONDS,
                                    known: self.class.process_known_stamps(@root, @key.identifier))
        @verified_boot = !handoff.nil?
        @identities = initial_identities
      rescue PrivateKey::Unavailable => e
        @snapshot = unavailable_snapshot(e.message)
        @identities = {}
        @verified_boot = false
      end

      def scan(known: {}, **limits)
        started = Time.now.to_r
        scanner = Scanner.new(root: @root, output_dir: @output, key: @key, scopes: @rules, known: known, **limits)
        result = scanner.call
        record_initial_capture_metadata(scanner, started) unless @capture_stamps
        if result['complete']
          self.class.record_process_stamps(@root, @key.identifier, scanner.stamps, result['files'], now: started)
        end
        result
      end

      def record_initial_capture_metadata(scanner, started)
        @capture_stamps = scanner.stamps
        @capture_directory_links_empty = scanner.respond_to?(:directory_links?) && !scanner.directory_links?
        @capture_time_r = started
      end

      def current_regular_stamp(absolute)
        st = File.lstat(absolute)
        return nil unless st.file? && !st.symlink?

        [st.dev, st.ino, st.size, st.mtime.to_r, st.ctime.to_r]
      rescue SystemCallError
        nil
      end

      # The capture's stamps paired with its identities, for the recheck. A
      # snapshot that came from a boot handoff has no stamps in this process,
      # so the recheck then hashes everything, as before.
      #
      # @return [Hash{String => Array(Array, String)}]
      def known_identities
        return {} unless @capture_stamps

        files = @snapshot.fetch('files', {})
        @capture_stamps.filter_map { |path, stamp| [path, [stamp, files[path]]] if files[path] }.to_h
      end

      # The recheck repeats the capture's work, so its time budget scales with
      # that work: machine load must not turn an unchanged tree into a refusal.
      # The file and byte caps still bound the work itself.
      def recheck_seconds
        metrics = @snapshot.fetch('metrics', {})
        files = [metrics['visited_files'].to_i, @snapshot.fetch('files').size].max
        scaled = (files * RECHECK_SECONDS_PER_FILE) + (metrics['bytes'].to_i * RECHECK_SECONDS_PER_BYTE)
        scaled.clamp(Scanner::DEFAULT_LIMITS[:max_seconds], RECHECK_SECONDS_MAX)
      end

      def unavailable_snapshot(reason)
        { 'root' => @root, 'key_id' => '0' * 64, 'rules' => @rules.fingerprint,
          'extra_roots' => @rules.extra_roots, 'files' => {}, 'scope_paths' => {}, 'complete' => false,
          'errors' => [{ 'reason' => reason }], 'metrics' => {} }
      end
    end
  end
end
