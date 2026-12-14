# frozen_string_literal: true

require 'openssl'
require 'woods/source_inputs/private_key'
require 'woods/source_inputs/scopes'
require 'woods/watch/watcher'

module Woods
  module SourceInputs
    # Unlike the watcher's best-effort walk, every incomplete read is evidence
    # against claiming complete source coverage. No Rails application is booted.
    class Scanner # rubocop:disable Metrics/ClassLength -- one bounded traversal owns its counters and read checks
      DEFAULT_LIMITS = { max_files: 50_000, max_bytes: 128 * 1024 * 1024, max_seconds: 10.0 }.freeze
      # The capture is the only record of what extraction consumed: a file it
      # misses aborts the run. Machine load must not cut it short, so its
      # clock only catches a stalled filesystem. The file and byte caps
      # still bound the work itself.
      CAPTURE_SECONDS = 120.0
      THREADED_HASH_BATCH = 64
      THREADED_HASH_WORKERS = 4
      THREADED_HASH_MIN_BYTES = 1_048_576
      class BudgetExceeded < StandardError; end

      attr_reader :root, :scopes

      # The stamps ({#stamp}) of every file the last {#call} hashed, by
      # relative path. In-memory only: a recheck in the same process hands
      # them back as +known+ so an untouched file is not read twice.
      attr_reader :stamps

      # Whether the last {#call} traversed any symlinked directory.
      def directory_links?
        !@directory_links.empty?
      end

      # @param known [Hash{String => Array(Array, String)}] relative path →
      #   [stamp, identity] from an earlier scan in this process. A file whose
      #   device, inode, size, mtime and ctime all match keeps that identity
      #   without being re-read; any difference re-hashes it.
      def initialize(root:, output_dir:, key:, scopes: Scopes.new, known: {}, priority_paths: [], **limits) # rubocop:disable Metrics/ParameterLists -- one keyword per binding
        @root = SourcePathEncoding.expand(root)
        @output_dir = SourcePathEncoding.expand(output_dir)
        @key = key
        @scopes = scopes
        @known = known
        @priority_paths = Array(priority_paths)
        @limits = DEFAULT_LIMITS.merge(limits)
        return if @limits.values.all? { |value| value.is_a?(Numeric) && value.finite? && value.positive? }

        raise ArgumentError, 'source scan limits must be finite and positive'
      end

      def call
        reset
        walk
        verify_directory_links
        result
      rescue BudgetExceeded => e
        error(e.message)
        result
      rescue SystemCallError, IOError
        error('source_tree_unavailable')
        result
      rescue EncodingError, SourcePathEncoding::Invalid
        error('undecodable_source_path')
        result
      end

      private

      def reset
        @captured_at = Time.now.to_f
        @started = monotonic
        @files = {}
        @stamps = {}
        @scope_paths = {}
        @errors = []
        @bytes = 0
        @visited = 0
        @reused = 0
        @directory_links = {}
        @visited_directories = {}
        @priority_visited = {}
        @priority_checked = {}
        @pending_hashes = []
        @threaded_hashing = threaded_hashing_eligible?
      end

      def threaded_hashing_eligible?
        return false if @limits[:max_files] < 500 || @limits[:max_bytes] < THREADED_HASH_MIN_BYTES ||
                        @limits[:max_seconds] < 1.0
        return false if defined?(RSpec::Mocks) && RSpec::Mocks.space.registered?(File)

        true
      rescue StandardError
        false
      end

      def walk
        raise Errno::ENOENT, @root unless File.directory?(@root)

        @resolved_root = SourcePathEncoding.utf8!(File.realpath(@root))
        @resolved_output = File.directory?(@output_dir) ? resolved_path(@output_dir) : nil
        scan_priority_paths
        pending = children(@root).map { |path| [path, [@resolved_root]] }
        until pending.empty?
          path, ancestors = pending.pop
          scan_entry(path, pending, ancestors)
        end
        flush_pending_hashes
      end

      def scan_priority_paths
        @priority_paths.each { |relative| scan_priority_path(relative) }
      end

      def scan_priority_path(relative)
        check_budget!
        parts = priority_parts(relative)
        return unless parts

        ancestors = resolve_priority_ancestors(parts[0...-1])
        return @priority_checked[relative] = true unless ancestors

        visit_priority_leaf(File.join(@root, relative), relative, ancestors.last)
      rescue SystemCallError, IOError
        @priority_checked[relative] = true
      end

      def priority_parts(relative)
        parts = relative.to_s.split('/')
        parts unless parts.empty? || parts.any? { |part| part.empty? || part == '.' || part == '..' }
      end

      def resolve_priority_ancestors(directories)
        ancestors = [@resolved_root]
        current_rel = nil
        directories.each do |segment|
          current_rel = current_rel ? "#{current_rel}/#{segment}" : segment
          real = resolve_priority_dir(File.join(@root, current_rel), current_rel, ancestors)
          return nil unless real

          ancestors << real
        end
        ancestors
      end

      def resolve_priority_dir(dir_path, current_rel, ancestors)
        return nil if ignored_directory?(dir_path, current_rel)

        stat = File.lstat(dir_path)
        return nil unless directory_entry?(dir_path, stat)

        real = resolved_path(dir_path)
        return nil if inside_output_dir?(real) || ancestors.include?(real)

        @directory_links[dir_path] = real if stat.symlink?
        real
      end

      def inside_output_dir?(real)
        @resolved_output && (real == @resolved_output || real.start_with?("#{@resolved_output}/"))
      end

      def visit_priority_leaf(path, relative, parent)
        stat = File.lstat(path) unless ignored_directory?(path, relative)
        return @priority_checked[relative] = true if !stat || directory_entry?(path, stat)

        @visited += 1
        check_budget!
        visit(path, relative, stat, parent, immediate: true)
        @priority_visited[relative] = true
        @priority_checked[relative] = true
      end

      def scan_entry(path, pending, ancestors)
        check_budget!
        path = decoded_entry(path)
        return unless path

        relative = path.delete_prefix("#{@root}/")
        return if @priority_visited[relative] || ignored_directory?(path, relative)

        stat = File.lstat(path)
        if directory_entry?(path, stat)
          @visited += 1 if stat.symlink?
          check_budget!
          descend(path, relative, pending, ancestors, stat: stat)
          return
        end

        @visited += 1
        check_budget!
        visit(path, relative, stat, ancestors.last)
      rescue SystemCallError, IOError
        error('source_tree_unavailable', relative)
      end

      def directory_entry?(path, stat)
        stat.directory? || (stat.symlink? && File.directory?(path))
      end

      # Scope each logical descendant independently. Directory names do not
      # establish whether their children are inputs (package.yml can occur
      # outside app/lib). External entries may be enumerated, but visit refuses
      # any consumed file outside the root before opening its contents.
      def descend(path, relative, pending, ancestors, stat:)
        symlink = stat.symlink?
        real = if symlink
                 SourcePathEncoding.utf8!(File.realpath(path))
               else
                 "#{ancestors.last}/#{File.basename(path)}"
               end
        return if inside_output_dir?(real)

        if ancestors.include?(real)
          error('source_directory_cycle', relative)
          return
        end

        if symlink
          @directory_links[path] = real
        else
          @visited_directories[path] = [stat.dev, stat.ino]
        end
        branch = ancestors + [real]
        pending.concat(children(path).map { |child| [child, branch] })
      end

      def verify_directory_links
        @directory_links.each do |path, target|
          check_budget!
          next if File.symlink?(path) && File.directory?(path) && resolved_path(path) == target

          error('source_changed_during_read', path.delete_prefix("#{@root}/"))
        rescue SystemCallError, IOError
          error('source_changed_during_read', path.delete_prefix("#{@root}/"))
        end
        verify_visited_directories
      end

      def verify_visited_directories
        @visited_directories.each do |path, expected_id|
          check_budget!
          st = File.lstat(path)
          next if !st.symlink? && st.directory? && [st.dev, st.ino] == expected_id

          error('source_changed_during_read', path.delete_prefix("#{@root}/"))
        rescue SystemCallError, IOError
          error('source_changed_during_read', path.delete_prefix("#{@root}/"))
        end
      end

      # An unreadable entry cannot certify completeness, but must not hide
      # accessible siblings. Keep traversal order deterministic and bounded.
      def children(path)
        Dir.children(path, encoding: Encoding::BINARY).sort.reverse.map { |name| File.join(path.b, name) }
      rescue SystemCallError, IOError
        error('source_tree_unavailable', path == @root ? nil : path.delete_prefix("#{@root}/"))
        []
      end

      def decoded_entry(path)
        decoded = SourcePathEncoding.utf8(path)
        return decoded if decoded

        @visited += 1
        check_budget!
        relative = path.b.delete_prefix("#{@root}/".b)
        error('undecodable_source_path', SourcePathEncoding.diagnostic(relative))
        nil
      end

      def ignored_directory?(path, relative)
        return true if path == @output_dir || path.start_with?("#{@output_dir}/")
        return false if declared_path?(relative)

        Watch::TreeScan.hidden?(relative) ||
          Watch::TreeScan.ignored?(relative, Watch::Watcher::DEFAULT_IGNORED_DIRECTORIES)
      end

      def declared_path?(relative)
        @scopes.extra_roots.any? do |root|
          relative == root || relative.start_with?("#{root}/") || root.start_with?("#{relative}/")
        end
      end

      # Refuse external paths and unreadable inputs without hashing their bytes.
      #
      # @param stat [File::Stat] the entry's own `lstat`
      # @param parent [String] the resolved path of the directory holding it
      def visit(path, relative, stat, parent, immediate: false)
        consumers = @scopes.for_path(relative)
        return if consumers.empty?

        real, target = resolved_entry(path, stat, parent)
        return error('external_source_path', relative) unless real.start_with?("#{@resolved_root}/")

        entry = { path: path, relative: relative, real: real, current: stamp(target),
                  stat: stat, consumers: consumers, immediate: immediate }
        record_or_hash_entry(entry)
      rescue SystemCallError, IOError
        error('source_file_unreadable', relative)
      rescue EncodingError, SourcePathEncoding::Invalid
        error('undecodable_source_path', SourcePathEncoding.diagnostic(relative))
      end

      def record_or_hash_entry(entry)
        relative = entry[:relative]
        current = entry[:current]
        consumers = entry[:consumers]
        known = known_identity(relative, current)
        return record(relative, known, current, consumers) if known

        if defer_hash?(entry[:stat], immediate: entry[:immediate])
          @pending_hashes << [entry[:path], relative, entry[:real], current, consumers]
          flush_pending_hashes if @pending_hashes.size >= THREADED_HASH_BATCH
        else
          identity = read_identity(entry[:path], entry[:real], current, symlink: entry[:stat].symlink?)
          record(relative, identity, current, consumers) if identity
        end
      end

      # An entry's resolved path and the stat of what it resolves to.
      #
      # Only a symlink needs resolving. Any other entry resolves to its own
      # name under its directory's resolved path, which {#descend} already
      # holds, and its `lstat` is its `stat`. Resolving every file again cost
      # a walk of each path's components: most of a scan of an unchanged tree.
      #
      # @return [Array(String, File::Stat)]
      def resolved_entry(path, stat, parent)
        return ["#{parent}/#{File.basename(path)}", stat] unless stat.symlink?

        real = SourcePathEncoding.utf8!(File.realpath(path))
        [real, File.stat(real)]
      end

      def record(relative, identity, current, consumers)
        @files[relative] = identity
        @stamps[relative] = current
        consumers.each { |scope| (@scope_paths[scope] ||= []) << relative }
      end

      # The identity an earlier scan recorded for an unchanged file. ctime
      # moves on every write, rename and permission change and cannot be set
      # from user space, so an equal stamp means the bytes are the ones that
      # were hashed. Only {#result}'s +files+ reuse it; the file still counts
      # toward the visit budget.
      def known_identity(relative, current)
        stamp, identity = @known[relative]
        return nil unless stamp && identity && stamp == current

        @reused += 1
        identity
      end

      def read_identity(path, resolved, expected, symlink: false)
        open_source_file(resolved) do |file|
          opened_stat = file.stat
          before = stamp(opened_stat)
          return nil unless opened_source_valid?(path, resolved, opened_stat, before == expected, symlink: symlink)

          identity = hash_stream(file)
          return identity if post_read_stable?(path, resolved, file, before, symlink: symlink)

          error('source_changed_during_read', path.delete_prefix("#{@root}/"))
          nil
        end
      end

      def open_source_file(resolved, &block)
        flags = File::RDONLY | File::NONBLOCK
        flags |= File::NOFOLLOW if defined?(File::NOFOLLOW)
        File.open(resolved, flags, &block)
      end

      def flush_pending_hashes
        return if @pending_hashes.empty?

        batch = @pending_hashes
        @pending_hashes = []
        if batch.size < 16
          batch.each do |path, relative, real, current, consumers|
            identity = read_identity(path, real, current, symlink: false)
            record(relative, identity, current, consumers) if identity
          end
          return
        end

        results = hash_batch_threaded(batch)
        merge_hashed_batch(batch, results)
      end

      def hash_batch_threaded(batch)
        workers = [THREADED_HASH_WORKERS, batch.size].min
        results = Array.new(batch.size)
        buckets = Array.new(workers) { [] }
        batch.each_index { |idx| buckets[idx % workers] << idx }
        key_bytes = @key.bytes
        budget = { remaining: @limits[:max_bytes] - @bytes, lock: Mutex.new }
        threads = buckets.map do |indices|
          Thread.new do
            hmac = OpenSSL::HMAC.new(key_bytes, OpenSSL::Digest.new('SHA256'))
            indices.each { |idx| results[idx] = hash_entry_isolated(batch[idx], hmac, budget) }
          end
        end
        threads.each(&:join)
        results
      end

      def defer_hash?(stat, immediate:)
        !immediate && @threaded_hashing && !stat.symlink? && @directory_links.empty?
      end

      def hash_entry_isolated(item, hmac, budget)
        _path, relative, resolved, expected, _consumers = item
        open_source_file(resolved) do |file|
          opened_stat = file.stat
          before = stamp(opened_stat)
          return [:error, 'source_changed_during_read', relative] unless before == expected
          return [:error, 'nonregular_source', relative] unless opened_stat.file?

          hash_opened_isolated(file, resolved, before, relative, hmac, budget)
        end
      rescue SystemCallError, IOError
        [:error, 'source_file_unreadable', relative]
      end

      def hash_opened_isolated(file, resolved, before, relative, hmac, budget) # rubocop:disable Metrics/ParameterLists -- isolated worker read state
        identity, bytes = hash_stream_isolated(file, hmac, budget)
        return [:budget, identity] if identity.is_a?(Symbol)
        return [:ok, identity, bytes] if before == stamp(file.stat) && before == stamp(File.stat(resolved))

        [:error, 'source_changed_during_read', relative]
      end

      def hash_stream_isolated(file, hmac, budget)
        digest = hmac.reset
        bytes = 0
        while (chunk = file.read(16_384))
          bytes += chunk.bytesize
          return [:scan_byte_budget, bytes] unless reserve_byte_budget?(budget, chunk.bytesize)
          return [:scan_time_budget, bytes] if time_budget_exceeded?

          digest.update(chunk)
        end
        [digest.hexdigest, bytes]
      end

      def reserve_byte_budget?(budget, chunk_size)
        budget[:lock].synchronize do
          budget[:remaining] -= chunk_size
          budget[:remaining] >= 0
        end
      end

      def time_budget_exceeded?
        now = monotonic
        now - @started > @limits[:max_seconds] || (@limits[:deadline] && now > @limits[:deadline])
      end

      def merge_hashed_batch(batch, results)
        batch.each_with_index do |(_path, relative, _real, current, consumers), idx|
          outcome = results[idx]
          case outcome[0]
          when :ok
            @bytes += outcome[2]
            check_budget!
            record(relative, outcome[1], current, consumers)
          when :budget
            raise BudgetExceeded, outcome[1].to_s
          when :error
            error(outcome[1], outcome[2])
          end
        end
      end

      def opened_source_valid?(path, resolved, opened_stat, stamp_ok, symlink:)
        pre_ok = (!symlink && @directory_links.empty?) || resolved_path(path) == resolved
        unless stamp_ok && pre_ok
          error('source_changed_during_read', path.delete_prefix("#{@root}/"))
          return false
        end
        return true if opened_stat.file?

        error('nonregular_source', path.delete_prefix("#{@root}/"))
        false
      end

      def post_read_stable?(path, resolved, file, before, symlink: false)
        before == stamp(file.stat) && before == stamp(File.stat(resolved)) &&
          ((!symlink && @directory_links.empty?) || resolved_path(path) == resolved)
      end

      def resolved_path(path)
        SourcePathEncoding.utf8!(File.realpath(path))
      end

      # One HMAC context per walk, reset per file: building a context costs
      # more than hashing a typical source file.
      def hash_stream(file)
        digest = (@hmac ||= OpenSSL::HMAC.new(@key.bytes, OpenSSL::Digest.new('SHA256'))).reset
        while (chunk = file.read(16_384))
          @bytes += chunk.bytesize
          check_budget!
          digest.update(chunk)
        end
        digest.hexdigest
      end

      def stamp(stat)
        [stat.dev, stat.ino, stat.size, stat.mtime.to_r, stat.ctime.to_r]
      end

      # +deadline+ (a monotonic time) ends the walk with the same reason as
      # +max_seconds+: a caller that spent part of its budget before the walk
      # passes the time it must finish by.
      def check_budget!
        now = monotonic
        raise BudgetExceeded, 'scan_time_budget' if now - @started > @limits[:max_seconds]
        raise BudgetExceeded, 'scan_time_budget' if @limits[:deadline] && now > @limits[:deadline]
        raise BudgetExceeded, 'scan_file_budget' if @visited > @limits[:max_files]
        raise BudgetExceeded, 'scan_byte_budget' if @bytes > @limits[:max_bytes]
      end

      def error(reason, path = nil)
        @errors << { 'reason' => reason, 'path' => path }.compact if @errors.size < 20
      end

      def result
        data = { 'root' => @root, 'key_id' => @key.identifier, 'rules' => @scopes.fingerprint,
                 'captured_at' => @captured_at,
                 'extra_roots' => @scopes.extra_roots, 'files' => @files.sort.to_h,
                 'scope_paths' => @scope_paths.transform_values(&:sort).sort.to_h,
                 'errors' => @errors, 'complete' => @errors.empty?,
                 'metrics' => { 'visited_files' => @visited, 'hashed_files' => @files.size - @reused,
                                'reused_files' => @reused, 'bytes' => @bytes,
                                'elapsed_ms' => ((monotonic - @started) * 1000).round(3) } }
        data['checked_paths'] = @priority_checked.keys.sort unless @priority_paths.empty?
        data
      end

      def monotonic
        Process.clock_gettime(Process::CLOCK_MONOTONIC)
      end
    end
  end
end
