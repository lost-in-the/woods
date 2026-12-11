# frozen_string_literal: true

require 'pathname'
require_relative 'diagnostic_redaction'

module Woods
  # @api private
  #
  # A read of a file inside an index directory that never follows a symbolic
  # link below the index root.
  #
  # A path is given as a root and a path relative to it. The read refuses,
  # with a {Refused} naming the root-relative path and the reason, when the
  # relative path is absolute or leaves the root once normalised, when any
  # component below the root is a symbolic link, or when the final entry is
  # not a regular file. The root itself may be a symlink or a bind mount.
  # A refusal never carries the file's bytes or an absolute host path.
  #
  # Absence is not a refusal: a missing file or directory raises the
  # +Errno::ENOENT+ a plain +File.read+ raises, so callers keep their
  # existing answer for it.
  #
  # The final component is opened without following a symlink and judged by
  # its own descriptor. The components above it are checked with +lstat+
  # before the open; Ruby has no +openat+, so a directory swapped for a
  # symlink between that check and the open is not caught. Placing such a
  # link already needs write access to the index directory.
  module IndexFile
    # An error whose message Woods wrote, naming no more than an
    # index-relative path and a reason: never a byte or a value read from a
    # file. Such a message may reach a client; any other error's may not.
    module OwnMessage; end

    # Never through a symlink, never blocking on a FIFO placed where a file belongs.
    OPEN_FLAGS = File::RDONLY | File::NOFOLLOW | File::NONBLOCK

    # A read refused by the rules above.
    class Refused < IOError
      include OwnMessage

      # @return [Symbol] :absolute, :escapes, :invalid, :symlink,
      #   :non_directory, :non_regular, :hard_link (a file opened for an
      #   in-place write that has another name), or :identity (a unit body
      #   naming another identifier)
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
        identity: 'unit identity mismatch'
      }.freeze

      # @param reason [Symbol] a key of {MESSAGES}
      # @param relative [String, nil]
      def initialize(reason, relative = nil)
        @reason = reason
        @relative = relative
        message = MESSAGES.fetch(reason)
        super(relative ? "#{message}: #{relative}" : message)
      end
    end

    module_function

    # Read a file, tagged like +File.read+ (the default external encoding)
    # unless +encoding+ is given.
    #
    # @param root [String, Pathname] the index root
    # @param relative [String, Pathname] a path below +root+
    # @param encoding [String, Encoding, nil] external encoding to tag the content with
    # @return [String]
    # @raise [Refused]
    # @raise [Errno::ENOENT] when nothing is at the path
    def read(root, relative, encoding: nil)
      IndexFile.open(root, relative) do |file|
        file.set_encoding(encoding) if encoding
        file.read
      end
    end

    # Read a file's bytes.
    #
    # @param (see .read)
    # @return [String] binary content
    # @raise (see .read)
    def binread(root, relative)
      IndexFile.open(root, relative) do |file|
        file.binmode
        file.read
      end
    end

    # {.read}, or nil when nothing at all, not even a link, is at the path.
    #
    # @param (see .read)
    # @return [String, nil]
    # @raise [Refused]
    def read_if_present(root, relative, encoding: nil)
      read(root, relative, encoding: encoding)
    rescue Errno::ENOENT
      nil
    end

    # Whether an entry of any kind, even a dangling link, is at the path,
    # judged by +lstat+, so a pre-check before a read never treats a link as
    # absent.
    #
    # @param (see .read)
    # @return [Boolean]
    # @raise [Refused] when the path is unacceptable or a component above the
    #   final entry is a symlink
    def present?(root, relative)
      File.lstat(checked_path(root, relative_path(relative)))
      true
    rescue Errno::ENOENT
      false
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
      stat = File.lstat(checked_path(root, clean))
      raise Refused.new(:symlink, clean) if stat.symlink?
      raise Refused.new(:non_regular, clean) unless stat.file?
      raise Refused.new(:hard_link, clean) if writable && stat.nlink > 1

      true
    rescue Errno::ENOENT
      false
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
      stat = File.lstat(path)
      raise Refused.new(:symlink, clean) if stat.symlink?
      raise Refused.new(:non_regular, clean) unless stat.file?

      File.open(path, OPEN_FLAGS) do |file|
        raise Refused.new(:non_regular, clean) unless file.stat.file?

        yield file
      end
    rescue Errno::ELOOP
      # No cause: the system error's message names the absolute path.
      raise Refused.new(:symlink, clean), cause: nil
    end

    # A directory below the root that may be a symlink, as long as its real
    # path stays inside the root: the rule {IndexArtifact#promote} applies to
    # a dump directory. Files below it are then read with that directory as
    # the root.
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

    # @param relative [String, Pathname]
    # @return [String] the normalised relative path
    # @raise [Refused] when it is empty, holds a NUL byte, ends in a slash, is
    #   not valid in its encoding, is absolute or leaves the root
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

    # @return [Boolean] whether +text+ can name a file: not empty, valid in
    #   its encoding, no NUL, no trailing slash
    def file_name_text?(text)
      !text.empty? && text.valid_encoding? && !text.include?("\0") && !text.end_with?('/')
    end

    # The absolute path of +clean+ once every component above the final one
    # is a real directory.
    #
    # @return [String]
    # @raise [Errno::ENOENT] when a component is absent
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
    private_class_method :checked_path, :file_name_text?
  end
end

require_relative 'index_file/directories'
require_relative 'index_file/files'
require_relative 'index_file/host_paths'
require_relative 'index_file/parse'
