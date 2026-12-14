# frozen_string_literal: true

require 'pathname'
require 'fileutils'
require 'forwardable'
require_relative 'generation_pins'
require_relative 'atomic_file'
require_relative 'index_file'

module Woods
  # Writer-side owner of the per-generation payload directories.
  #
  # An index published flat is a directory of independently-written files, so a
  # reader refreshing mid-publish can load a unit from generation N+1 beside a
  # graph from N. Publishing each generation's payload into its own immutable
  # directory and naming that directory from +generation.json+ makes the single
  # atomic write of that one file the commit point for the whole payload.
  #
  # The reader half resolves the pointer ({Woods::MCP::IndexReader#payload_dir});
  # this is the half that builds what it points at.
  #
  # @example Publishing a generation
  #   payloads = Woods::PayloadStore.new(output_dir)
  #   dir = payloads.create(next_generation)
  #   payloads.clone(payloads.path_for(current_generation), dir)  # incremental
  #   # ... write the run's changes into `dir` ...
  #   generation.bump!(reason: 'incremental', payload: Woods::PayloadStore.name_for(next_generation))
  #   payloads.prune(keep: 3, protect: next_generation)
  #
  # Keep publication and retention under one payload owner.
  class PayloadStore # rubocop:disable Metrics/ClassLength
    DIRNAME = 'payloads'

    # How many payload generations to retain, overridable per host via
    # WOODS_PAYLOAD_RETENTION (read by Extractor#payload_retention). Three is
    # the current generation plus two a pinned reader might still be inside.
    DEFAULT_RETENTION = 3

    # @param output_dir [String, Pathname] index output directory
    def initialize(output_dir)
      @root = Pathname.new(output_dir.to_s)
    end

    # @return [Pathname] the directory holding every generation's payload
    def root
      @root.join(DIRNAME)
    end

    # The pointer a {Woods::Generation} carries for a generation's payload.
    #
    # Relative to the output directory by contract: the reader resolves it
    # against its own index root, which is not the absolute path the writer
    # used whenever the index is read through a volume mount.
    #
    # @param number [Integer] generation number
    # @return [String]
    def self.name_for(number)
      "#{DIRNAME}/gen-#{number}"
    end

    # @param number [Integer] generation number
    # @return [Pathname] where that generation's payload lives (may not exist)
    def path_for(number)
      @root.join(self.class.name_for(number))
    end

    extend Forwardable

    # Pin/unpin return whether persistent state changed. Pins are sorted
    # positive generation numbers, scoped to this index and retained on disk.
    def_delegators :generation_pins, :pin, :unpin, :pins

    # Create the payload directory for a generation and return it.
    #
    # An existing directory is **emptied** rather than reused. It can only be
    # there because an earlier run built a payload and then failed before
    # bumping the generation — nothing points at it, and merging this run's
    # files into that run's leftovers publishes a mixture of the two.
    # Persistently pinned destinations are refused, including counter resets.
    #
    # @param number [Integer] generation number this payload will be published as
    # @return [Pathname]
    def create(number)
      replace_unpinned(number) { |dir| FileUtils.mkdir_p(dir.to_s) }
    end

    # Correct a staged payload's number without replacing persistent pins.
    # @return [Pathname] the destination
    def rename(source, number)
      # rename, not mv: mv moves into a destination that is a directory.
      replace_unpinned(number, source: source) { |dir| File.rename(source.to_s, dir.to_s) }
    end

    # Prefix of a writer's private staging directory. Never matches the
    # `gen-<n>` pattern, so retention, pins and readers never treat a stage
    # as a generation.
    STAGE_PREFIX = '.stage-'

    # How long another writer's stage must sit untouched before a writer that
    # holds the lock may sweep it. Far beyond any lease: the only stages this
    # old belong to a writer that crashed, or one so long obsolete that its
    # resumed run failing is the right outcome.
    ABANDONED_STAGE_AGE = 24 * 60 * 60

    # @param number [Integer] the generation the stage expects to publish as
    # @param owner [String] the writer's lock token (or another per-run
    #   unique string)
    # @return [Pathname] where that writer stages (may not exist)
    def stage_path_for(number, owner)
      raise ArgumentError, 'invalid stage owner' unless owner.to_s.match?(/\A[A-Za-z0-9_-]+\z/)

      root.join("#{STAGE_PREFIX}#{number}-#{owner}")
    end

    # Create a writer's private staging directory and return it.
    #
    # Unlike {#create}, nothing here can touch another writer's work: the
    # name carries this writer's own token, so the only directory it may
    # empty is one this writer created earlier under the same token.
    #
    # @param number [Integer]
    # @param owner [String]
    # @return [Pathname]
    def create_stage(number, owner)
      stage = stage_path_for(number, owner)
      IndexFile.writable_directory(@root, DIRNAME, contained: true)
      FileUtils.rm_rf(stage.to_s)
      FileUtils.mkdir_p(stage.to_s)
      stage
    end

    # Move a finished stage into place as generation +number+.
    #
    # The caller runs this inside its writer fence, with the marker still
    # naming +number - 1+, so +gen-<number>+ is not the published payload. An
    # existing one is a leftover from a run that never published and is
    # replaced, exactly as {#create} always did; a persistently pinned one is
    # refused.
    #
    # The rename is made durable before this returns: `payloads/` itself is
    # fsynced, so a marker written durably afterwards can never name a
    # `gen-<n>` whose directory entry a crash could still lose. (The tree
    # flush before promotion persists the stage's contents and its
    # `.stage-*` entry, not the rename.)
    #
    # @param stage [Pathname] a directory from {#create_stage}
    # @param number [Integer]
    # @return [Pathname] the promoted payload directory
    def promote(stage, number)
      promoted = rename(stage, number)
      AtomicFile.fsync_directory(root.to_s)
      promoted
    end

    # Remove this writer's own stage. Only a path under {STAGE_PREFIX} is
    # ever removed, so a caller holding a promoted payload's path cannot
    # delete a generation through this.
    #
    # @param stage [Pathname, nil]
    # @return [void]
    def discard_stage(stage)
      return unless stage && stage?(stage)

      FileUtils.rm_rf(stage.to_s)
    end

    # @param path [Pathname, String]
    # @return [Boolean] whether +path+ names a staging directory of this store
    def stage?(path)
      path = Pathname.new(path.to_s)
      path.dirname.expand_path == root.expand_path && path.basename.to_s.start_with?(STAGE_PREFIX)
    end

    # Remove other writers' stages that have been abandoned for longer than
    # +older_than+ seconds. Called by a writer that holds the lock; a stage
    # younger than that is left alone even when its writer has been taken
    # over, so a takeover never deletes a stage another writer may still be
    # writing.
    #
    # @param except [Pathname, nil] the caller's own stage
    # @param older_than [Numeric]
    # @return [Array<String>] the names removed
    # @raise [IndexFile::Refused] when +payloads/+ is a link out of the output directory
    def sweep_abandoned_stages(except: nil, older_than: ABANDONED_STAGE_AGE)
      return [] unless removable_root?

      own = except && Pathname.new(except.to_s).expand_path
      root.children.filter_map do |child|
        next unless abandoned_stage?(child, own, older_than)

        FileUtils.rm_rf(child.to_s)
        child.basename.to_s
      end
    end

    # Populate +target+ with the contents of +source+ using hardlinks.
    #
    # This is what makes publishing a whole payload per generation affordable
    # on an incremental run: an unchanged file costs a directory entry rather
    # than a copy.
    #
    # It is safe **only because every writer against a payload goes through
    # {Woods::AtomicFile}**, which renames a fresh tempfile over the path. A
    # rename replaces the directory entry and leaves the old inode alone, so
    # the previous generation keeps its bytes. A bare +File.write+ to a cloned
    # path would edit the inode both generations share and corrupt the one a
    # reader is still pinned to.
    #
    # A missing source is a no-op — the first payload has nothing to clone.
    #
    # +source+ must be a directory inside the output directory: a real one,
    # or a link that resolves inside it ({IndexFile.contained_directory}).
    # Anything else is refused, never cloned; every entry below it is then
    # judged ({#replicate}).
    #
    # @param source [Pathname, String] the previous generation's payload
    # @param target [Pathname, String] a directory returned by {#create}
    # @param without_json [Array<String>] names of top-level directories of
    #   +source+ whose +*.json+ files are left out, for a caller that will
    #   write every one of them again; their other entries are still cloned
    # @return [void]
    # @raise [IndexFile::Refused] when +source+ resolves outside the output directory or is not a directory
    CLONE_THREADS = 4

    def clone(source, target, without_json: [])
      from = File.expand_path(source.to_s)
      return unless IndexFile.contained_directory(@root, seed_relative(from, strict: true))

      to = target.to_s
      FileUtils.mkdir_p(to)
      excluded = without_json.empty? ? nil : without_json.to_set
      subdirs = []
      clone_directory([from, to, false, true], pending: subdirs, excluded: excluded)
      clone_subdirs(subdirs, excluded: excluded)
    end

    def clone_subdirs(subdirs, excluded:)
      return if subdirs.empty?

      if subdirs.size >= 4 && parallel_fs_safe?
        clone_subdirs_threaded(subdirs, excluded: excluded)
      else
        pending = subdirs.dup
        clone_directory(pending.pop, pending: pending, excluded: excluded) until pending.empty?
      end
    end
    private :clone_subdirs

    def clone_subdirs_threaded(subdirs, excluded:)
      workers = [CLONE_THREADS, subdirs.size].min
      buckets = Array.new(workers) { [] }
      subdirs.each_with_index { |frame, idx| buckets[idx % workers] << frame }
      errors = Array.new(workers)
      threads = buckets.each_with_index.map do |bucket, idx|
        Thread.new do
          pending = bucket.dup
          clone_directory(pending.pop, pending: pending, excluded: excluded) until pending.empty?
        rescue StandardError => e
          errors[idx] = e
        end
      end
      threads.each(&:join)
      first_error = errors.compact.first
      raise first_error if first_error
    end
    private :clone_subdirs_threaded

    def parallel_fs_safe?
      return true unless defined?(RSpec::Mocks)

      space = RSpec::Mocks.space
      !space.registered?(File) && !space.registered?(FileUtils)
    rescue StandardError
      false
    end
    private :parallel_fs_safe?

    def clone_directory(frame, pending:, excluded:)
      source_dir, target_dir, json_free, at_root = frame
      Dir.each_child(source_dir) do |name|
        entry = "#{source_dir}/#{name}"
        destination = "#{target_dir}/#{name}"
        if json_free && name.end_with?('.json')
          next unless File.lstat(entry).directory?

          FileUtils.mkdir_p(destination)
          pending << [entry, destination, false, false]
        else
          replicate(entry, destination, pending, json_free: at_root && excluded&.include?(name) == true)
        end
      end
    end
    private :clone_directory

    # Remove superseded payload directories, newest-first.
    #
    # +protect+ is never removed however the count works out: it is the
    # generation +generation.json+ names, and removing it would leave every
    # reader resolving a stale pointer back to the flat root.
    #
    # A directory numbered ABOVE +protect+ cannot be a generation still
    # ahead of us in a legitimate history — the counter only advances by
    # bumping past the currently published number — so it can only be a
    # leftover from before `generation.json` was lost and the counter
    # restarted lower. `sort.last(keep)` would otherwise read those stale
    # high numbers as "newest" and retain them forever while pruning the
    # genuinely-previous generation, so unpinned ones are removed regardless
    # of +keep+; ordinary retention then applies only to +protect+ and
    # below.
    #
    # Directories that do not parse as a generation payload are left alone —
    # retention only owns what it created.
    #
    # @param keep [Integer] how many payload generations to retain
    # @param protect [Integer] the currently published generation number
    # A reader pins a payload by holding a shared advisory lock on its
    # +manifest.json+. Retention takes the same file's exclusive lock without
    # waiting and skips the generation when another process is still reading
    # it. The operating system releases the shared lock if a reader crashes,
    # so there are no PID leases to expire and no stale marker to guess at.
    # The next publish retries every skipped generation normally.
    #
    # The manifest is the lock target rather than a reader-created sidecar so
    # the Index MCP remains a read-only consumer and payloads written before
    # this protocol remain protectable. Each published generation has its own
    # manifest inode: writers replace a cloned manifest through AtomicFile
    # before publishing, preserving generation-local lock identity.
    #
    # Persistent pins survive process exits and are retained in addition to
    # the recent-generation budget. Yields skipped number and :persistent_pin.
    # @return [Array<Integer>] the generation numbers removed
    # @raise [IndexFile::Refused] when +payloads/+ is a link out of the output directory
    def prune(keep:, protect:, &on_skip)
      return [] unless removable_root?

      generation_pins.synchronize do |pins|
        remove_generation_dirs(retention_candidates(keep, protect), pins: pins, &on_skip)
      end
    end

    # Hardlink where the filesystem allows it, copy where it does not — a
    # payload spanning a device boundary (a bind mount inside the output
    # directory) must still publish, just without the saving.
    #
    # Public so a caller seeding a payload from something other than
    # {#clone} — {Woods::Extractor#seed_payload_from_flat_root}, which walks
    # an allowlist of flat-root entries rather than a whole directory tree —
    # gets the same cross-device fallback. A bare +FileUtils.ln+ there raised
    # on every run on a filesystem that disallows hardlinks (e.g. some
    # overlay/bind-mount setups), degrading every run to a flat publish and
    # never once giving the fallback a chance to run.
    #
    # The source must be a regular file: a symbolic link or a special file is
    # refused before anything is linked or copied.
    #
    # @param source [Pathname, String] file to link or copy
    # @param destination [Pathname, String] where it should land
    # @param stat [File::Stat, nil] the source's +lstat+, when the caller has it
    # @return [void]
    # @raise [IndexFile::Refused] when the source is not a regular file,
    #   naming its path relative to the output directory
    def link_or_copy(source, destination, stat: nil)
      stat ||= File.lstat(source.to_s)
      raise IndexFile::Refused.new(:symlink, seed_relative(source)) if stat.symlink?
      raise IndexFile::Refused.new(:non_regular, seed_relative(source)) unless stat.file?

      File.link(source.to_s, destination.to_s)
    rescue Errno::EXDEV, Errno::EPERM, Errno::EMLINK, NotImplementedError
      FileUtils.cp(source.to_s, destination.to_s)
    end

    private

    # @param strict [Boolean] keep a path that leaves the output directory as
    #   it is (`../...`), for {IndexFile} to refuse, rather than shorten it
    # @return [String] +path+ relative to the output directory
    def seed_relative(path, strict: false)
      relative = Pathname.new(File.expand_path(path.to_s)).relative_path_from(@root.expand_path).to_s
      !strict && relative.start_with?('..') ? File.basename(path.to_s) : relative
    end

    def abandoned_stage?(child, own, older_than)
      return false unless child.basename.to_s.start_with?(STAGE_PREFIX) && child.directory?
      return false if own && child.expand_path == own

      Time.now - child.mtime > older_than
    rescue Errno::ENOENT
      false
    end

    def replace_unpinned(number, source: nil)
      dir = path_for(number)
      FileUtils.mkdir_p(@root)
      IndexFile.writable_directory(@root, DIRNAME, contained: true)
      generation_pins.synchronize do |pins|
        protected_paths = pins.map { |pin| path_for(pin).expand_path }
        if pins.include?(number) || (source && protected_paths.include?(Pathname.new(source).expand_path))
          raise IOError, 'Cannot replace or move a persistently pinned generation'
        end

        FileUtils.rm_rf(dir.to_s)
        yield dir
      end
      dir
    end

    def generation_pins
      @generation_pins ||= GenerationPins.new(@root)
    end

    def retention_candidates(keep, protect)
      eligible, superseded = generation_dirs.partition { |number, _| number <= protect }
      retained = eligible.map(&:first).sort.last(keep)
      prunable = eligible.reject { |number, _| number == protect || retained.include?(number) }
      superseded + prunable
    end

    # @param pairs [Array<Array(Integer, Pathname)>]
    # @return [Array<Integer>] the generation numbers removed
    def remove_generation_dirs(pairs, pins:)
      pairs.filter_map do |number, dir|
        if pins.include?(number)
          yield number, :persistent_pin if block_given?
          next
        end
        remove_generation_dir(number, dir)
      end
    end

    # @return [Integer, nil] the removed generation, or nil while pinned
    def remove_generation_dir(number, dir)
      manifest = dir.join('manifest.json')
      return remove_unlocked_generation(number, dir) unless manifest.file?

      IndexFile.open_file(manifest, File::RDONLY) do |file|
        return nil unless file.flock(File::LOCK_EX | File::LOCK_NB)

        remove_unlocked_generation(number, dir)
      end
    rescue IndexFile::Refused, Errno::ENOENT
      # An incomplete/orphaned payload has no readable contract a reader can
      # pin, and a linked or special manifest is no reader's lock. Retention
      # still owns that directory; removing it unlinks a link, never its target.
      remove_unlocked_generation(number, dir)
    end

    # Whether +payloads/+ is there to remove entries from: a real directory,
    # or a link resolving inside the output directory. A link out of it is
    # refused before any child is listed or removed.
    #
    # @return [Boolean]
    # @raise [IndexFile::Refused]
    def removable_root?
      IndexFile.writable_directory(@root, DIRNAME, contained: true, create: false)
      root.directory?
    end

    # @return [Integer]
    def remove_unlocked_generation(number, dir)
      path = dir.to_s
      remove_children_parallel(path) if parallel_remove_eligible?(path)
      FileUtils.rm_rf(path)
      number
    end

    def parallel_remove_eligible?(path)
      parallel_fs_safe? && File.directory?(path) && !File.symlink?(path)
    end

    def remove_children_parallel(path)
      children = Dir.children(path)
      return if children.size < 4

      workers = [CLONE_THREADS, children.size].min
      buckets = Array.new(workers) { [] }
      children.each_with_index { |name, idx| buckets[idx % workers] << File.join(path, name) }
      buckets.map { |bucket| Thread.new { bucket.each { |child| FileUtils.rm_rf(child) } } }.each(&:join)
    end

    # @return [Array<Array(Integer, Pathname)>]
    def generation_dirs
      root.children.filter_map do |child|
        match = child.directory? ? child.basename.to_s.match(/\Agen-(\d+)\z/) : nil
        [match[1].to_i, child] if match
      end
    end

    # Classify once: Find.find followed by File.directory? queried metadata
    # twice per file, costly on FUSE/virtiofs mounts. Parents are created before
    # their children, so regular files need no extra parent-directory checks.
    # A symbolic link (to a file or a directory) or any entry that is neither
    # a directory nor a regular file is refused, never copied, linked or
    # descended into: the copy fallback, and a link(2) that follows links,
    # would turn it into a regular file holding what it points at.
    #
    # @param entry [String] source entry
    # @param destination [String] where it belongs in the target
    # @param pending [Array] directories still to visit
    # @return [void]
    # +json_free+ marks a directory whose +*.json+ files the caller rewrites;
    # it applies to that directory only, not to directories below it.
    def replicate(entry, destination, pending, json_free: false)
      stat = File.lstat(entry)
      if stat.directory?
        FileUtils.mkdir_p(destination)
        pending << [entry, destination, json_free, false]
      else
        link_or_copy(entry, destination, stat: stat)
      end
    end
  end
end
