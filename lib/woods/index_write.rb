# frozen_string_literal: true

require 'fileutils'
require 'pathname'
require 'tempfile'
require_relative 'index_file'

module Woods
  # @api private
  #
  # The one file write below an index directory. The directory is judged by
  # {IndexFile.writable_directory} first, so nothing is created or written
  # through a link below the root. The file is written to a temp file
  # renamed into place, so a link or a hard link at its name is never
  # written through; a final component that is a symlink or not a regular
  # file is refused, and nothing is written. A refused or failed write leaves
  # the existing file as it was.
  #
  # A replaced file keeps its mode, and one without owner write permission is
  # refused with the EACCES an in-place write gave, so a write never widens
  # or overrides a file's permissions. Because files are replaced by rename,
  # the directory holding them must be writable by the user running Woods.
  module IndexWrite
    module_function

    # @param root [String, Pathname] the index root (itself may be a link)
    # @param relative [String, Pathname] a file path below +root+
    # @param content [String, nil] bytes to write, as given; nil when a block
    #   writes them instead
    # @param contained [Boolean] accept a directory link resolving inside the
    #   root ({IndexFile.writable_directory}); only for the dump directories
    # @param mode [Integer, nil] permissions of the written file; nil keeps an
    #   existing file's mode, and gives a new one what +File.write+ would
    #   (0666 less the umask)
    # @param durable [Boolean] fsync the temp file before the rename
    # @param prefix [String] the temp file's name prefix
    # @yieldparam io [File] the binary temp file, for a caller that streams
    # @return [void]
    # @raise [IndexFile::Refused]
    # @raise [Errno::EACCES] when the existing file has no owner write
    #   permission (mode nil), or the directory is not writable; the message
    #   names the index-relative path
    def write(root, relative, content = nil, contained: false, mode: nil, durable: false, prefix: '.woods-') # rubocop:disable Metrics/ParameterLists
      clean = IndexFile.relative_path(relative)
      parent = writable_parent(root, clean, contained)
      path = File.join(root.to_s, clean)
      final_mode = replacement_mode(path, clean, mode)

      tmp = temp_file(prefix, parent, clean)
      begin
        tmp.binmode
        block_given? ? yield(tmp) : tmp.write(content)
        tmp.flush
        tmp.fsync if durable
        tmp.close
        File.chmod(final_mode, tmp.path)
        File.rename(tmp.path, path)
      ensure
        tmp.close!
      end
      nil
    end

    # @return [String] the file's directory, judged and created
    def writable_parent(root, clean, contained)
      directory = File.dirname(clean)
      return IndexFile.writable_directory(root, directory, contained: contained).to_s unless directory == '.'

      FileUtils.mkdir_p(root.to_s)
      root.to_s
    end

    # @return [Integer] the mode to give the written file: +mode+, else the
    #   existing file's, else what +File.write+ gives a new file
    # @raise [Errno::EACCES] when +mode+ is nil and the existing file has no
    #   owner write permission, as an in-place write would
    def replacement_mode(path, clean, mode)
      existing = existing_mode(path, clean)
      return mode if mode
      raise Errno::EACCES, clean if existing&.nobits?(0o200)

      existing || (0o666 & ~File.umask)
    end

    # @return [Integer, nil] the existing regular file's permission bits, nil
    #   when nothing is there
    # @raise [IndexFile::Refused] for a symlink or a file that is not regular
    def existing_mode(path, clean)
      stat = File.lstat(path)
      raise IndexFile::Refused.new(:symlink, clean) if stat.symlink?
      raise IndexFile::Refused.new(:non_regular, clean) unless stat.file?

      stat.mode & 0o7777
    rescue Errno::ENOENT
      nil
    end

    # @return [Tempfile] a temp file in +parent+
    # @raise [Errno::EACCES] naming the index-relative directory, never the
    #   absolute temp path, when +parent+ is not writable
    def temp_file(prefix, parent, clean)
      Tempfile.new(prefix, parent)
    rescue Errno::EACCES
      directory = File.dirname(clean)
      raise Errno::EACCES, "index directory must be writable by the user running Woods: #{directory}", cause: nil
    end
    private_class_method :writable_parent, :replacement_mode, :existing_mode, :temp_file
  end
end
