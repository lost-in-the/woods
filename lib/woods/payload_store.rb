# frozen_string_literal: true

require 'pathname'
require 'fileutils'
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
  class PayloadStore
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

    # Create the payload directory for a generation and return it.
    #
    # An existing directory is **emptied** rather than reused. It can only be
    # there because an earlier run built a payload and then failed before
    # bumping the generation — nothing points at it, and merging this run's
    # files into that run's leftovers publishes a mixture of the two.
    #
    # @param number [Integer] generation number this payload will be published as
    # @return [Pathname]
    # @raise [IndexFile::Refused] when +payloads/+ is a link leaving the
    #   output directory or not a directory ({IndexFile.writable_directory}),
    #   checked before anything is removed
    def create(number)
      IndexFile.writable_directory(@root, DIRNAME, contained: true)
      dir = path_for(number)
      FileUtils.rm_rf(dir.to_s)
      FileUtils.mkdir_p(dir.to_s)
      dir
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
    # @return [void]
    # @raise [IndexFile::Refused] when +source+ resolves outside the output directory or is not a directory
    def clone(source, target)
      from = File.expand_path(source.to_s)
      return unless IndexFile.contained_directory(@root, seed_relative(from, strict: true))

      to = target.to_s
      FileUtils.mkdir_p(to)
      pending = [[from, to]]
      until pending.empty?
        source_dir, target_dir = pending.pop
        Dir.each_child(source_dir) do |name|
          entry = File.join(source_dir, name)
          destination = File.join(target_dir, name)
          replicate(entry, destination, pending)
        end
      end
    end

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
    # genuinely-previous generation, so they are always removed regardless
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
    # @return [Array<Integer>] the generation numbers removed
    def prune(keep:, protect:)
      # A payloads/ link leaving the output directory is refused before any
      # generation directory under it is listed or removed.
      return [] unless IndexFile.contained_directory(@root, DIRNAME)

      eligible, superseded = generation_dirs.partition { |number, _| number <= protect }
      retained = eligible.map(&:first).sort.last(keep)
      prunable = eligible.reject { |number, _| number == protect || retained.include?(number) }

      remove_generation_dirs(superseded + prunable)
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

    # @param pairs [Array<Array(Integer, Pathname)>]
    # @return [Array<Integer>] the generation numbers removed
    def remove_generation_dirs(pairs)
      pairs.filter_map { |number, dir| remove_generation_dir(number, dir) }
    end

    # @return [Integer, nil] the removed generation, or nil while pinned
    def remove_generation_dir(number, dir)
      manifest = dir.join('manifest.json')
      return remove_unlocked_generation(number, dir) unless manifest.file?

      lock = IndexFile.open_file(dir.join('manifest.json'), File::RDONLY)
      begin
        return nil unless lock.flock(File::LOCK_EX | File::LOCK_NB)

        remove_unlocked_generation(number, dir)
      ensure
        lock.close
      end
    rescue Errno::ENOENT, IndexFile::Refused
      # An incomplete/orphaned payload has no readable contract a reader can
      # pin. Retention still owns and may remove that directory.
      remove_unlocked_generation(number, dir)
    end

    # @return [Integer]
    def remove_unlocked_generation(number, dir)
      FileUtils.rm_rf(dir.to_s)
      number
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
    def replicate(entry, destination, pending)
      stat = File.lstat(entry)
      if stat.directory?
        FileUtils.mkdir_p(destination)
        pending << [entry, destination]
      else
        link_or_copy(entry, destination, stat: stat)
      end
    end
  end
end
