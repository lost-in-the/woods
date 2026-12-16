# frozen_string_literal: true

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
  # The final component is opened without following a symlink and judged by
  # its own descriptor. The components above it are checked with +lstat+
  # before the open; Ruby has no +openat+, so a directory swapped for a
  # symlink between that check and the open is not caught. That window is an
  # accepted limit: placing such a link already needs write access to the
  # index directory. A payload or dump directory that is a contained link
  # ({.contained_directory}) is resolved again on every read, which is the
  # same window for that one link.
  #
  # A refusal never carries the system error as its +cause+: that error's
  # message names the absolute path.
  #
  # Nothing is cached, so every read judges the directory as it is now.
  #
  # {Impact::Artifacts} is built on it. The rule lives in one other place,
  # kept separate because it carries more than the read: the Index Server
  # reader's own unit reads ({MCP::IndexReader}, with its cache and
  # descriptor signature). `spec/index_read_guards_agree_spec.rb` runs the
  # same forms through both.
  module IndexFile
    # Never through a symlink, never blocking on a FIFO placed where a file belongs.
    OPEN_FLAGS = File::RDONLY | File::NOFOLLOW | File::NONBLOCK

    # A read refused by the rules above. An IOError, so MCP tools answer
    # `corrupt_artifact` for it.
    class Refused < IOError
      # @return [Symbol] :absolute, :escapes, :invalid, :symlink,
      #   :non_directory, :non_regular, :hard_link, :missing or :unreadable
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
        hard_link: 'hard-linked file in the index',
        missing: 'missing index file',
        unreadable: 'unreadable index file'
      }.freeze

      # @param reason [Symbol] a key of {MESSAGES}
      # @param relative [String, nil]
      # @param detail [String, nil] appended in parentheses (an error class)
      def initialize(reason, relative = nil, detail = nil)
        @reason = reason
        @relative = relative
        message = MESSAGES.fetch(reason)
        message = "#{message}: #{relative}" if relative
        message = "#{message} (#{detail})" if detail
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
    def read(root, relative)
      IndexFile.open(root, relative) { |file| file.binmode.read.force_encoding(Encoding::UTF_8) }
    end

    # Read a file's bytes.
    #
    # @param (see .read)
    # @return [String] binary content
    # @raise [Refused]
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

    # Open a regular file below the root and yield its descriptor.
    #
    # @param (see .read)
    # @yieldparam file [File] opened with {OPEN_FLAGS}, checked as a regular file
    # @return [Object] the block's value
    # @raise [Refused]
    def open(root, relative, &block)
      clean = relative_path(relative)
      open_regular_file(checked_path(root, clean), clean, &block)
    rescue Errno::ENOENT, Errno::ENOTDIR
      raise Refused.new(:missing, clean), cause: nil
    rescue SystemCallError => e
      raise Refused.new(:unreadable, named_part(clean, e), e.class.name), cause: nil
    end

    # Open a direct child of an already-verified directory (from {.directory})
    # using {OPEN_FLAGS} and verifying the opened descriptor is a regular file.
    # Avoids repeating ancestor `lstat` traversals when scanning hundreds of
    # unit files in one type directory while preserving leaf symlink/non-regular
    # refusal semantics.
    #
    # @param verified_dir [Pathname, String] directory already verified by {.directory}
    # @param name [String] direct child basename (must not contain `/` or be `.`/`..`)
    # @param relative [String] relative path for refusal diagnostics
    # @yieldparam file [File] opened with {OPEN_FLAGS}, checked as a regular file
    # @return [Object] the block's value
    # @raise [Refused]
    def open_in_directory(verified_dir, name, relative:, &block)
      raise Refused, :invalid if invalid_child_name?(name)

      open_regular_file(File.join(verified_dir.to_s, name), relative, &block)
    end

    def open_regular_file(path, clean)
      File.open(path, OPEN_FLAGS) do |file|
        raise Refused.new(:non_regular, clean) unless file.stat.file?

        yield file
      end
    rescue Errno::ELOOP
      raise Refused.new(:symlink, clean), cause: nil
    rescue Errno::ENOENT, Errno::ENOTDIR
      raise Refused.new(:missing, clean), cause: nil
    rescue SystemCallError => e
      raise Refused.new(:unreadable, named_part(clean, e), e.class.name), cause: nil
    end

    def invalid_child_name?(name)
      name.empty? || name == '.' || name == '..' || name.include?('/') || name.include?("\0")
    end
    private_class_method :open_regular_file, :invalid_child_name?

    # Whether a regular file is at the path, for a caller that opens it by
    # name itself (a SQLite database): nothing there is fine, a symlink or
    # any other kind of entry is refused.
    #
    # @param (see .read)
    # @param writable [Boolean] when true, also refuse hard-linked files so
    #   in-place writers (such as SQLite) cannot alter another link's target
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

    # @param relative [String, Pathname]
    # @return [String] the normalised relative path
    # @raise [Refused] when it is empty, holds a NUL byte, is absolute or
    #   leaves the root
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
    rescue SystemCallError => e
      raise Refused.new(:unreadable, named_part(clean, e), e.class.name), cause: nil
    end

    # The absolute path of +clean+ once every component above the final one
    # is a real directory. A missing component is left for the open to report.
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

    # The part of +clean+ a refusal may name: a name too long to open was
    # built from an index value (an identifier), so only its directory is.
    def named_part(clean, error)
      error.is_a?(Errno::ENAMETOOLONG) ? File.dirname(clean) : clean
    end
    private_class_method :entry, :checked_path, :file_name_text?, :named_part
  end
end

require_relative 'index_file/directories'
require_relative 'index_file/files'
require_relative 'index_file/host_paths'
