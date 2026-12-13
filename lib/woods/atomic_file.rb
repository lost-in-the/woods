# frozen_string_literal: true

require 'fileutils'
require 'tempfile'

module Woods
  # Crash-safe file writes via a temp file + atomic rename.
  #
  # Extracted from the pattern in {Woods::IndexArtifact} (whose own
  # +atomic_write+ is private and instance-level) so any component that writes
  # many files — e.g. the Obsidian exporter writing a vault of notes — can reuse
  # it. If the process dies mid-write, the destination file is either the old
  # content or the new content, never a torn partial.
  #
  # @example
  #   Woods::AtomicFile.write("tmp/woods/obsidian_vault/models/User.md", note_body)
  module AtomicFile # rubocop:disable Metrics/ModuleLength -- write, durability and read helpers share one contract
    module_function

    # Atomically write +content+ to +path+, creating parent directories.
    #
    # Permissions are explicit per artifact (O1): the default is the
    # restrictive 0600 Tempfile already uses, and only an artifact with a
    # documented cross-boundary consumer passes a wider mode (today exactly
    # one: the watch daemon's +watch_status.json+, read by host-side hooks
    # through a bind mount).
    #
    # +durable:+ chooses when the bytes are forced to the disk, never whether
    # the write is atomic. Both paths go tempfile, chmod, rename, so a reader
    # sees the old content or the new content and never a torn partial.
    # +durable: false+ drops the two forced flushes (the temp file's own
    # +fsync+ and the containing directory's), which is the whole cost of the
    # write on a journalling filesystem: roughly 8.9ms per file against
    # 0.11ms without, measured on btrfs.
    #
    # It is only safe for a file with no reader until something else commits
    # it. Woods' payload files qualify: every reader resolves through
    # +generation.json+, and that pointer is written durably after
    # {.sync_directory_tree} has flushed the payload it names. A file whose
    # readers do not go through the pointer (the watch daemon's status, the
    # update check's cache, an export, an embedding checkpoint) must stay
    # durable.
    #
    # @param path [String, Pathname] destination path
    # @param content [String] file content
    # @param mode [Integer] permissions for the written file (default 0600)
    # @param durable [Boolean] force the bytes to disk before returning
    #   (default true). Pass false only for a file that something else makes
    #   durable before any reader can resolve it.
    # @param replace [Boolean] when true (default), always write to a sibling
    #   tempfile and atomically rename into place. Pass false only when creating
    #   brand-new files inside an unpublished private staging directory; uses
    #   O_CREAT|O_EXCL directly and falls back to temp+rename if +path+ already
    #   exists, so an existing or hardlinked inode is never mutated in place.
    # @return [void]
    DEFAULT_MODE = 0o600

    def write(path, content, mode: DEFAULT_MODE, durable: true, replace: true)
      path = path.to_s
      directory = File.dirname(path)
      return if !replace && write_exclusive_new?(path, directory, content, mode: mode, durable: durable)

      # O_EXCL so a name collision fails instead of truncating a sibling's
      # temp file. Binary mode so the content's bytes (e.g. UTF-8) are
      # written verbatim regardless of the process's default external
      # encoding.
      tmp, file = open_exclusive(directory, mode)
      write_stream(file, content, mode: mode, durable: durable)
      File.rename(tmp, path)
      fsync_directory(directory) if durable
    rescue StandardError
      # Only a file this call created is ours to remove; a name that was
      # already taken never got this far (see {.open_exclusive}).
      File.unlink(tmp) if tmp && File.exist?(tmp)
      raise
    end

    # Fast path for creating a brand-new file inside a private staging directory.
    # Returns true when written directly, false when +path+ already exists so the
    # caller falls back to atomic temp+rename without touching the existing inode.
    def write_exclusive_new?(path, directory, content, mode:, durable:)
      file = open_exclusive_path(path, directory, mode)
      return false unless file

      begin
        write_stream(file, content, mode: mode, durable: durable)
      rescue StandardError
        FileUtils.rm_f(path)
        raise
      end
      fsync_directory(directory) if durable
      true
    end

    def write_stream(file, content, mode:, durable:)
      # fchmod on the open descriptor: the umask applied at creation can
      # strip bits from any mode, the default 0600 included (a mask of
      # 0200 would publish 0400), so the destination is born with exactly
      # the requested permissions.
      file.chmod(mode)
      file.binmode
      file.write(content)
      file.flush
      file.fsync if durable
    ensure
      file.close
    end

    def open_exclusive_path(path, directory, mode)
      retried = false
      begin
        File.open(path, File::WRONLY | File::CREAT | File::EXCL, mode)
      rescue Errno::ENOENT
        raise if retried

        FileUtils.mkdir_p(directory)
        retried = true
        retry
      rescue Errno::EEXIST
        nil
      end
    end

    # A sibling name no other writer will pick: pid, thread, and a counter.
    # Cheaper than Tempfile (no finalizer, no lock file, no stat of the
    # directory) — on a payload of ten thousand files that is most of the
    # write phase's system time.
    def temp_path(directory)
      @sequence ||= 0
      @sequence_lock ||= Mutex.new
      n = @sequence_lock.synchronize { @sequence += 1 }
      File.join(directory, ".woods-#{Process.pid}-#{Thread.current.object_id}-#{n}.tmp")
    end

    # Attempts at a fresh temp name before giving up on a directory whose
    # names keep colliding.
    TEMP_ATTEMPTS = 8

    # Create and open a temp file this call owns, creating its directory on
    # first use rather than checking for it on every write. A name that
    # already exists is left untouched and another is tried.
    #
    # @return [Array(String, File)] the temp path and its open handle
    # @raise [Errno::EEXIST] when every attempt collided
    def open_exclusive(directory, mode)
      attempts = 0
      begin
        tmp = temp_path(directory)
        [tmp, File.open(tmp, File::WRONLY | File::CREAT | File::EXCL, mode)]
      rescue Errno::ENOENT
        raise if attempts.positive? && File.directory?(directory)

        FileUtils.mkdir_p(directory)
        attempts += 1
        retry
      rescue Errno::EEXIST
        attempts += 1
        raise if attempts >= TEMP_ATTEMPTS

        retry
      end
    end

    # Make every file under +directory+ durable with one filesystem flush.
    #
    # The counterpart to {.write}'s +durable: false+. Thousands of per-file
    # +fsync+ calls and one +syncfs+ buy the same guarantee for a payload that
    # is published all at once, and cost 71.3s against 1.0s for 8000 files on
    # btrfs.
    #
    # Strategies, in order, first one that works wins:
    #
    # 1. +syncfs(2)+ on a descriptor for +directory+, through Fiddle. Linux
    #    only, and flushes exactly the one filesystem the payload is on.
    # 2. +sync -f <dir>+ (GNU coreutils), the same call through a subprocess.
    # 3. +sync+ with no arguments (BSD/macOS), which flushes everything
    #    mounted rather than one filesystem, but is still one call.
    # 4. an +fsync+ on every file and directory in the tree.
    #
    # The last resort is what keeps the guarantee honest: the chain never
    # silently does nothing, it only ever gets slower.
    #
    # Fiddle is optional. Hosts that cannot use it start with +sync -f+.
    #
    # @param directory [String, Pathname] the tree to flush
    # @return [Symbol, nil] the strategy that ran (+:syncfs+, +:sync_f+,
    #   +:sync+, +:fsync_pass+), or nil when the directory does not exist
    def sync_directory_tree(directory)
      directory = directory.to_s
      return nil unless File.directory?(directory)

      strategy = syncfs(directory) || sync_f(directory) || plain_sync || fsync_pass(directory)
      log_sync_strategy(strategy, directory)
      strategy
    end

    # @return [Symbol, nil] +:syncfs+ when the libc call succeeded
    def syncfs(directory)
      call = syncfs_function
      return nil unless call

      succeeded = File.open(directory, File::RDONLY) { |dir| call.call(dir.fileno).zero? }
      succeeded ? :syncfs : nil
    rescue StandardError
      nil
    end

    # Resolve the libc symbol once per process, including when it is unavailable.
    #
    # @return [Fiddle::Function, nil]
    def syncfs_function
      return @syncfs_function if defined?(@syncfs_function)

      @syncfs_function = resolve_syncfs_function
    end

    def resolve_syncfs_function
      unless defined?(Fiddle.dlopen)
        # Ruby 3.4 warns on undeclared Fiddle requires under Bundler, and 4.0
        # moved it out of the default gems. Bundler activates declared gems at setup.
        return if defined?(Bundler) && Gem::Version.new(RUBY_VERSION) >= Gem::Version.new('3.4') &&
                  !Gem.loaded_specs.key?('fiddle')

        require 'fiddle'
      end

      Fiddle::Function.new(Fiddle.dlopen(nil)['syncfs'], [Fiddle::TYPE_INT], Fiddle::TYPE_INT)
    rescue LoadError, StandardError
      # Fiddle or the libc symbol is unavailable. Try the next flush strategy.
      nil
    end
    private_class_method :resolve_syncfs_function

    # @return [Symbol, nil] +:sync_f+ when `sync -f` exited 0
    def sync_f(directory)
      :sync_f if system('sync', '-f', '--', directory, out: File::NULL, err: File::NULL)
    rescue StandardError
      nil
    end

    # @return [Symbol, nil] +:sync+ when a bare `sync` exited 0
    def plain_sync
      :sync if system('sync', out: File::NULL, err: File::NULL)
    rescue StandardError
      nil
    end

    # @return [Symbol] always +:fsync_pass+; this is the floor of the chain
    def fsync_pass(directory)
      Dir.glob(File.join(directory, '**', '*'), File::FNM_DOTMATCH).each do |entry|
        next if %w[. ..].include?(File.basename(entry))

        fsync_path(entry)
      end
      fsync_path(directory)
      # The directory entry that names this tree lives in the parent, so a
      # freshly created (or renamed) payload directory is only durable once
      # the parent is flushed too. The three faster strategies flush a whole
      # filesystem and cover this for free; only the scoped pass has to say
      # it.
      fsync_path(File.dirname(directory))
      :fsync_pass
    end

    # @param path [String] file or directory to flush
    # @return [void]
    def fsync_path(path)
      flags = File::RDONLY | File::NONBLOCK
      flags |= File::NOFOLLOW if defined?(File::NOFOLLOW)
      File.open(path, flags, &:fsync)
    rescue Errno::EINVAL, Errno::ENOTSUP, Errno::EISDIR, Errno::ENOENT, Errno::EACCES, Errno::ELOOP, Errno::ENXIO
      nil
    end

    # @return [void]
    def log_sync_strategy(strategy, directory)
      return unless defined?(Rails) && Rails.respond_to?(:logger) && Rails.logger

      Rails.logger.debug { "[Woods] payload sync via #{strategy} on #{directory}" }
    end

    def fsync_directory(directory)
      File.open(directory, File::RDONLY, &:fsync)
    rescue Errno::EINVAL, Errno::ENOTSUP, Errno::EISDIR
      nil
    end

    # Read a file Woods wrote, as UTF-8.
    #
    # The counterpart to {.write}, and not a nicety. {.write} goes through
    # `binmode` so the content's bytes land verbatim — but a plain `File.read`
    # tags what comes back with the process's *default external encoding*, and
    # a container with no locale set (`LANG=C`, the default in a plain Docker
    # image — precisely where the watch daemon is documented to run) makes that
    # US-ASCII. Any byte above 0x7F then raises
    # `Encoding::InvalidByteSequenceError` on the first `JSON.parse`.
    #
    # That is not hypothetical for Woods' own artifacts: the daemon writes
    # status reasons containing em dashes, so one ordinary lock contention
    # under `LANG=C` used to break `woods:watch_status`, the hook sync's
    # daemon-deference check and the `woods_status` tool until something
    # rewrote the file with an ASCII-only reason.
    #
    # @param path [String, Pathname] file to read
    # @return [String] UTF-8 content
    def read(path)
      File.read(path.to_s, encoding: Encoding::UTF_8)
    end

    # Read a regular UTF-8 artifact contained under +root+, refusing symlinks
    # and non-regular files at the opened file descriptor.
    #
    # +root+ itself may be a symlink (for example a Capistrano-style
    # +current/tmp/woods -> shared/tmp/woods+ deploy link); any symlinked
    # subdirectory below +root+, parent path escaping +root+, leaf symlink, or
    # non-regular file (FIFO, socket, device, directory) raises {IOError}.
    #
    # @param path [String, Pathname] file to read
    # @param root [String, Pathname] containment root directory
    # @return [String] UTF-8 content
    def read_contained(path, root:)
      parent_real, basename = assert_contained_parent!(path, root)
      open_path = File.join(parent_real, basename)
      flags = File::RDONLY | File::NONBLOCK
      flags |= File::NOFOLLOW if defined?(File::NOFOLLOW)
      File.open(open_path, flags) do |file|
        raise IOError, "non-regular index artifact: #{path}" unless file.stat.file?

        file.binmode.read.force_encoding(Encoding::UTF_8)
      end
    rescue Errno::ELOOP
      raise IOError, "symlink index artifact: #{path}"
    end

    def assert_contained_parent!(path, root)
      root_expanded = File.expand_path(root.to_s)
      root_real = File.realpath(root_expanded)
      path_expanded = File.expand_path(path.to_s)
      parent_expanded = File.dirname(path_expanded)

      assert_no_symlink_subdirs!(root_expanded, root_real, parent_expanded)

      parent_real = File.realpath(parent_expanded)
      unless parent_real == root_real || parent_real.start_with?(path_prefix(root_real))
        raise IOError, "index artifact outside root: #{path}"
      end

      [parent_real, File.basename(path_expanded)]
    end
    private_class_method :assert_contained_parent!

    def assert_no_symlink_subdirs!(root_expanded, root_real, parent_expanded)
      return if parent_expanded == root_expanded || parent_expanded == root_real

      base = [root_expanded, root_real].find { |candidate| parent_expanded.start_with?(path_prefix(candidate)) }
      return unless base

      current = base
      parent_expanded.delete_prefix(path_prefix(base)).split(File::SEPARATOR).each do |segment|
        current = File.join(current, segment)
        raise IOError, "symlink index directory: #{current}" if File.lstat(current).symlink?
      end
    end
    private_class_method :assert_no_symlink_subdirs!

    def path_prefix(dir)
      dir == File::SEPARATOR ? dir : "#{dir}#{File::SEPARATOR}"
    end
    private_class_method :path_prefix
  end
end
