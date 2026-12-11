# frozen_string_literal: true

require 'fileutils'
require 'json'
require 'pathname'

module Woods
  # The one safe read of a file inside an index directory.
  #
  # A path is given as a root and a path relative to it. The read refuses,
  # with a {Refused} naming the root-relative path and the reason, when the
  # relative path is absolute or leaves the root once normalised, when any
  # component below the root is a symbolic link, or when the final entry is
  # not a regular file. The root itself may be a symlink or a bind mount.
  # A refusal never carries the file's bytes or an absolute host path.
  #
  # Any other failure to open or read (a missing file, a permission error)
  # raises the +SystemCallError+ the open raised, as a plain read does, so
  # each caller keeps its own contract for an absent or unreadable file.
  #
  # The final component is opened without following a symlink and judged by
  # its own descriptor. The components above it are checked with +lstat+
  # before the open; Ruby has no +openat+, so a directory swapped for a
  # symlink between that check and the open is not caught. That window is an
  # accepted limit: placing such a link already needs write access to the
  # index directory.
  #
  # A refusal never carries the system error as its +cause+: that error's
  # message names the absolute path.
  #
  # Nothing is cached, so every read judges the directory as it is now.
  #
  # Writes have their own check ({.writable_directory}): before Woods
  # creates or writes below the root, every existing directory component
  # must be a real directory (or, for a payload or dump directory, a link
  # whose real path stays inside the root). A file written into that
  # directory by a temp file and a rename replaces a link at its own name
  # rather than writing through it.
  module IndexFile # rubocop:disable Metrics/ModuleLength -- one rule for every index read and write
    # Never through a symlink, never blocking on a FIFO placed where a file belongs.
    OPEN_FLAGS = File::RDONLY | File::NOFOLLOW | File::NONBLOCK

    # A read refused by the rules above. An IOError, so MCP tools answer
    # `corrupt_artifact` for it.
    class Refused < IOError
      # @return [Symbol] :absolute, :escapes, :invalid, :symlink,
      #   :non_directory, :non_regular or :hard_link
      attr_reader :reason
      # @return [String, nil] the root-relative path that was refused, or the
      #   component below the root that broke the rule; nil when the path
      #   itself was unacceptable
      attr_reader :relative

      MESSAGES = {
        absolute: 'index path is absolute',
        escapes: 'index path leaves the index root',
        invalid: 'index path is not a relative file name',
        symlink: 'symlink below the index root',
        non_directory: 'not a directory below the index root',
        non_regular: 'not a regular file in the index',
        hard_link: 'hard-linked file in the index'
      }.freeze

      # @param reason [Symbol] a key of {MESSAGES}
      # @param relative [String, nil]
      def initialize(reason, relative = nil)
        @reason = reason
        @relative = relative
        message = MESSAGES.fetch(reason)
        message = "#{message}: #{relative}" if relative
        super(message)
      end
    end

    module_function

    # Read a file as UTF-8, the same bytes and encoding {AtomicFile.read}
    # returns, whatever the process encodings.
    #
    # @param root [String, Pathname] the index root
    # @param relative [String, Pathname] a path below +root+
    # @return [String] content tagged UTF-8 (not validated)
    # @raise [Refused]
    # @raise [SystemCallError] when the file is missing or cannot be read
    def read(root, relative)
      IndexFile.open(root, relative) { |file| file.binmode.read.force_encoding(Encoding::UTF_8) }
    end

    # Read a file's bytes.
    #
    # @param (see .read)
    # @return [String] binary content
    # @raise (see .read)
    def binread(root, relative)
      IndexFile.open(root, relative) { |file| file.binmode.read }
    end

    # {.read}, or nil when nothing at all, not even a link, is at the path.
    #
    # @param (see .read)
    # @return [String, nil]
    # @raise [Refused] for anything but absence
    def read_if_present(root, relative)
      present?(root, relative) ? read(root, relative) : nil
    end

    # Whether an entry of any kind is at the path, judged by +lstat+.
    #
    # @param (see .read)
    # @return [Boolean]
    # @raise [Refused] when the path is unacceptable or a component above the
    #   final entry is a symlink
    def present?(root, relative)
      !entry(root, relative).nil?
    end

    # A real directory below the root.
    #
    # @param (see .read)
    # @return [Pathname, nil] its path, or nil when nothing is there
    # @raise [Refused] when it is a symlink or not a directory
    def directory(root, relative)
      clean = relative_path(relative)
      stat = entry(root, clean)
      return nil unless stat
      raise Refused.new(:symlink, clean) if stat.symlink?
      raise Refused.new(:non_directory, clean) unless stat.directory?

      Pathname.new(File.join(root.to_s, clean))
    end

    # A directory below the root that may be a symlink, as long as its real
    # path stays inside the root: the rule {Generation#payload_dir} and
    # {IndexArtifact#validate_dump_dir!} apply to a payload or dump
    # directory. Files below it are then read with that directory as root.
    #
    # @param (see .read)
    # @return [Pathname, nil] the path as written, or nil when nothing (or a
    #   dangling link) is there
    # @raise [Refused] when it resolves outside the root or is not a directory
    def contained_directory(root, relative)
      clean = relative_path(relative)
      path = Pathname.new(File.join(root.to_s, clean))
      return nil unless path.exist?
      raise Refused.new(:escapes, clean) unless path.realpath.to_s.start_with?("#{Pathname.new(root.to_s).realpath}/")
      raise Refused.new(:non_directory, clean) unless path.directory?

      path
    rescue Errno::ENOENT
      nil
    end

    # Whether a regular file is at the path, for a caller that opens it by
    # name itself (a SQLite database): nothing there is fine, a symlink or
    # any other kind of entry is refused.
    #
    # @param (see .read)
    # @return [Boolean] true for a regular file, false when nothing is there
    # @raise [Refused]
    def regular_file?(root, relative, writable: false)
      clean = relative_path(relative)
      stat = entry(root, clean)
      return false unless stat
      raise Refused.new(:symlink, clean) if stat.symlink?
      raise Refused.new(:non_regular, clean) unless stat.file?
      raise Refused.new(:hard_link, clean) if writable && stat.nlink > 1

      true
    end

    # The directory a writer is about to create files in, checked first:
    # every component of +relative+ that exists must be a real directory, so
    # neither +mkdir_p+ nor a write, rename or removal follows a link below
    # the root. The root itself may be a link.
    #
    # +contained: true+ also accepts a link whose real path stays inside the
    # root, for the two families whose reads accept one ({.contained_directory}):
    # the payload directory and the dump directory. A write never succeeds
    # where the read of the same file refuses. A dangling or looping link is
    # refused in either form. A component swapped between this check and
    # the write is the same accepted window as for reads.
    #
    # @param (see .read)
    # @param contained [Boolean] accept a link resolving inside the root
    # @param create [Boolean] create the missing components
    # @return [Pathname] the directory
    # @raise [Refused] :symlink for a link (any link unless +contained+, and a
    #   dangling one), :escapes for a link resolving outside the root,
    #   :non_directory for anything else where a directory belongs
    def writable_directory(root, relative, contained: false, create: true)
      clean = relative_path(relative)
      parts = clean.split('/')
      parts.each_index do |index|
        component = parts[0..index].join('/')
        break unless writable_component?(root, component, contained)
      end
      path = Pathname.new(File.join(root.to_s, clean))
      FileUtils.mkdir_p(path.to_s) if create
      path
    end

    # @return [Boolean] false when nothing is at the component (the rest is created)
    # @raise [Refused] see {.writable_directory}
    def writable_component?(root, component, contained)
      path = File.join(root.to_s, component)
      stat = File.lstat(path)
      raise Refused.new(:non_directory, component), cause: nil unless stat.symlink? || stat.directory?
      return true unless stat.symlink?
      raise Refused.new(:symlink, component), cause: nil unless contained

      contained_component!(root, path, component)
    rescue Errno::ENOENT
      false
    end

    # @return [true]
    # @raise [Refused] see {.writable_directory}
    def contained_component!(root, path, component)
      real = File.realpath(path)
      raise Refused.new(:escapes, component), cause: nil unless real.start_with?("#{File.realpath(root.to_s)}/")
      raise Refused.new(:non_directory, component), cause: nil unless File.directory?(real)

      true
    rescue Errno::ENOENT, Errno::ELOOP
      raise Refused.new(:symlink, component), cause: nil
    end

    # Open a regular file below the root and yield its descriptor.
    #
    # @param (see .read)
    # @yieldparam file [File] opened with {OPEN_FLAGS}, checked as a regular file
    # @return [Object] the block's value
    # @raise (see .read)
    def open(root, relative)
      clean = relative_path(relative)
      path = checked_path(root, clean)
      File.open(path, OPEN_FLAGS) do |file|
        raise Refused.new(:non_regular, clean) unless file.stat.file?

        yield file
      end
    rescue Errno::ELOOP
      raise Refused.new(:symlink, clean), cause: nil
    rescue Errno::ENAMETOOLONG => e
      # A name too long to open was built from an index value (an
      # identifier): name its directory and the error class only.
      raise IOError, "index file name too long below #{File.dirname(clean)} (#{e.class})", cause: nil
    end

    # Single-file forms, for a file that sits directly in a known directory
    # (the index root's own records: generation.json, locks, state and sync
    # files, or an operator-configured log). Only the final component is
    # judged, so the directory itself may be a link.
    #
    # @param path [String, Pathname]
    # @return [String] UTF-8 content
    # @raise (see .read)
    def read_file(path)
      read(File.dirname(path.to_s), File.basename(path.to_s))
    end

    # @param path [String, Pathname]
    # @return [String, nil] nil when nothing, not even a link, is there
    # @raise [Refused] for anything but absence
    def read_file_if_present(path)
      read_if_present(File.dirname(path.to_s), File.basename(path.to_s))
    end

    # Open a file by name, creating it if +flags+ say so, but never through a
    # final-component symlink, never blocking on a FIFO, and only when the
    # opened descriptor is a regular file. Opened for writing, it must also
    # have no other name: an append or in-place write through a hard link
    # would change that other name's content. A read-only open accepts a
    # hard-linked file (seeded payloads share their files with the previous
    # generation).
    #
    # @param path [String, Pathname]
    # @param flags [Integer] File::RDONLY / WRONLY / RDWR / APPEND / CREAT ...
    # @param perm [Integer, nil] mode for a created file
    # @yieldparam file [File]
    # @return [Object] the block's value, or the open File without a block
    #   (a caller holding it as a lock closes it)
    # @raise [Refused] when the path is a symlink or not a regular file, or
    #   a hard-linked file opened for writing
    def open_file(path, flags, perm = nil, &block)
      relative = File.basename(path.to_s)
      truncate = flags.anybits?(File::TRUNC)
      open_flags = (flags & ~File::TRUNC) | File::NOFOLLOW | File::NONBLOCK
      file = File.open(path.to_s, open_flags, *[perm].compact) # rubocop:disable Style/FileOpen
      problem = descriptor_problem(file.stat, flags)
      if problem
        file.close
        raise Refused.new(problem, relative)
      end
      file.truncate(0) if truncate
      block ? file_block(file, &block) : file
    rescue Errno::ELOOP
      raise Refused.new(:symlink, relative), cause: nil
    rescue Errno::ENXIO
      raise Refused.new(:non_regular, relative), cause: nil
    end

    # Parse an index file's JSON. A parse error is raised again as a parse
    # error with a message of Woods' own (the file and the error class) and
    # no cause: the parser's message can quote the file's bytes, and an
    # unrescued error reaches whatever prints it (rake, an MCP SDK log).
    # A caller that indexes or iterates the result names the top-level shape
    # it needs: a well-formed file of another shape is refused the same way,
    # before any method is called on it (an error about the wrong receiver
    # can quote it).
    #
    # @param text [String] the file's content
    # @param name [String, Pathname] the index-relative file name, never an absolute path
    # @param options [Hash] passed to JSON.parse
    # @param expect [Class, nil] Hash or Array, the top-level value required
    # @return [Object]
    # @raise [JSON::ParserError]
    def parse_json(text, name, expect: nil, **options)
      data = parse_json_text(text, name, **options)
      return data if expect.nil? || data.is_a?(expect)

      shape = expect == Array ? 'array' : 'object'
      raise JSON::ParserError, "#{name} is not a JSON #{shape} (JSON::ParserError)", cause: nil
    end

    def parse_json_text(text, name, **options)
      JSON.parse(text, **options)
    rescue JSON::ParserError => e
      raise JSON::ParserError, "#{name} does not parse (#{e.class})", cause: nil
    end
    private_class_method :parse_json_text

    # What a reader may say about a failed read of an index file. A parse
    # or encoding error's own message can quote the file's bytes, and a
    # system error's names a path that can hold a name read from an index
    # file, so only their class is given; any other error's message names no
    # more than the reader chose to.
    #
    # @param error [Exception]
    # @param on [String, nil] a Woods-fixed, index-relative name the caller
    #   was working on (generation.json, a lock file, a type directory), named
    #   after a system error's class; never a name built from an index value
    # @return [String]
    def failure_detail(error, on: nil)
      quotes_bytes?(error) ? class_on(error, on) : error.message
    end

    # The cause a reader keeps for a failed read: none for a parse, encoding
    # or system error (their messages can quote file bytes or a path built
    # from them) or a refusal; any other error is kept.
    #
    # @param error [Exception]
    # @return [Exception, nil]
    def failure_cause(error)
      quotes_bytes?(error) || error.is_a?(Refused) ? nil : error
    end

    # How a failure is reported, to a log or a client: +Class: message+, or
    # the class alone for a parse, encoding or system error (see
    # {.failure_detail}).
    #
    # @param error [Exception]
    # @param on (see .failure_detail)
    # @return [String]
    def failure_summary(error, on: nil)
      quotes_bytes?(error) ? class_on(error, on) : "#{error.class}: #{error.message}"
    end

    # The class of +error+, and for a system error the fixed name it was on.
    def class_on(error, on)
      on && error.is_a?(SystemCallError) ? "#{error.class} on #{on}" : error.class.name
    end
    private_class_method :class_on

    # How a failure is reported where Woods cannot vouch for its message: in
    # woods_status, a reload reason, a boot warning or a log line. Woods' own
    # errors, I/O errors (a refusal among them), system errors and load
    # errors are reported as {failure_summary}; any other error by its class
    # alone, since its message can carry a value read from a file.
    #
    # @param error [Exception]
    # @return [String]
    def reported_failure(error)
      own = [IOError, SystemCallError, ScriptError].any? { |kind| error.is_a?(kind) } ||
            (defined?(Woods::Error) && error.is_a?(Woods::Error))
      own ? failure_summary(error) : error.class.name
    end

    # A NoMethodError names its receiver (before Ruby 3.3 by its inspect),
    # which can be a value read from an index file of the wrong shape. A
    # system error names its path, which a reader may have built from a name
    # an index file holds (a unit file name from an identifier); the rescue
    # site cannot tell, so its message is never given.
    def quotes_bytes?(error)
      [JSON::ParserError, EncodingError, NoMethodError, SystemCallError].any? { |kind| error.is_a?(kind) }
    end

    WRITE_FLAGS = File::WRONLY | File::RDWR | File::APPEND
    private_constant :WRITE_FLAGS

    # @return [Symbol, nil] the refusal for an opened descriptor, or nil
    def descriptor_problem(stat, flags)
      return :non_regular unless stat.file?

      :hard_link if flags.anybits?(WRITE_FLAGS) && stat.nlink > 1
    end

    def file_block(file)
      yield file
    ensure
      file.close unless file.closed?
    end

    # @param relative [String, Pathname]
    # @return [String] the normalised relative path
    # @raise [Refused] when it is empty, holds a NUL byte or invalid UTF-8,
    #   ends in a slash, is absolute or leaves the root
    def relative_path(relative)
      text = relative.to_s
      raise Refused, :invalid unless file_name_text?(text)

      path = Pathname.new(text)
      raise Refused, :absolute if path.absolute?

      clean = path.cleanpath.to_s
      raise Refused, :escapes if clean == '..' || clean.start_with?('../')
      raise Refused, :invalid if clean == '.'

      clean
    rescue ArgumentError, EncodingError
      raise Refused, :invalid, cause: nil
    end

    # @return [Boolean] whether +text+ can name a file: not empty, no NUL, no trailing slash
    def file_name_text?(text)
      !text.empty? && !text.include?("\0") && !text.end_with?('/')
    end

    # The +lstat+ of the final entry, after the components above it.
    #
    # @return [File::Stat, nil] nil when the entry or a directory above it is absent
    def entry(root, relative)
      clean = relative_path(relative)
      File.lstat(checked_path(root, clean))
    rescue Errno::ENOENT, Errno::ENOTDIR
      nil
    end

    # The absolute path of +clean+ once every component above the final one
    # is a real directory. A missing component raises Errno::ENOENT.
    #
    # @return [String]
    def checked_path(root, clean)
      parts = clean.split('/')
      parts[0...-1].each_index do |index|
        component = parts[0..index].join('/')
        stat = File.lstat(File.join(root.to_s, component))
        raise Refused.new(:symlink, component) if stat.symlink?
        raise Refused.new(:non_directory, component) unless stat.directory?
      end
      File.join(root.to_s, clean)
    end
    private_class_method :entry, :checked_path, :file_name_text?, :writable_component?, :contained_component!,
                         :file_block, :descriptor_problem, :quotes_bytes?
  end
end

require_relative 'index_file/host_paths'
