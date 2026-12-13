# frozen_string_literal: true

require 'fileutils'

module Woods
  # Files and folders whose path the host configures and may send anywhere: a
  # feedback or Console audit log (/dev/stdout is a link to a device in every
  # container) and a Markdown or Obsidian export. Below an index directory
  # such a path is an index path and follows every rule of {IndexFile};
  # anywhere else it is used as given.
  #
  # The index directories are passed at each use, so a caller judges against
  # the index it serves and the configured output directory as they are then.
  module IndexFile
    module_function

    # The configured output directory, read now.
    #
    # @return [String, nil]
    def configured_index_dir
      Woods.configuration.output_dir.to_s if Woods.respond_to?(:configuration)
    end

    # Where a host-configured directory sits below one of the index
    # directories: below it as written, or as resolved through real paths.
    #
    # @param index_dirs [String, Pathname, Array<String, Pathname, nil>]
    # @param directory [String, Pathname]
    # @return [Array(String, String), nil] the index root and the directory
    #   below it ('.' for the root itself), or nil when it is outside every one
    def host_index_directory(index_dirs, directory)
      expanded = File.expand_path(directory.to_s)
      Array(index_dirs).compact.map(&:to_s).reject(&:empty?).each do |index_dir|
        relative = index_relative_directory(File.expand_path(index_dir), expanded)
        return [index_dir, relative] if relative
      end
      nil
    end

    # Where a host-configured file sits below one of the index directories,
    # judged by its directory ({.host_index_directory}).
    #
    # @param index_dirs (see .host_index_directory)
    # @param path [String, Pathname]
    # @return [Array(String, String), nil] the index root and the path below
    #   it, or nil when the file is outside every index directory
    def host_index_path(index_dirs, path)
      expanded = File.expand_path(path.to_s)
      root, directory = host_index_directory(index_dirs, File.dirname(expanded))
      return nil unless root

      name = File.basename(expanded)
      [root, directory == '.' ? name : File.join(directory, name)]
    end

    # Open a host-configured file. Below an index directory its directories
    # must be real ({.writable_directory}, created when +flags+ include
    # CREAT) and it is opened by {.open_file}; elsewhere it is opened as given.
    #
    # @param index_dirs (see .host_index_directory)
    # @param path [String, Pathname]
    # @param flags [Integer]
    # @param perm [Integer, nil]
    # @yieldparam file [File]
    # @return [Object] the block's value
    # @raise [Refused] below an index directory, for a link or a file that is not regular
    def open_host_file(index_dirs, path, flags, perm = nil, &block)
      inside = host_index_path(index_dirs, path)
      return File.open(path.to_s, flags, *[perm].compact, &block) unless inside

      directory = File.dirname(inside.last)
      create = flags.anybits?(File::CREAT)
      if directory == '.'
        FileUtils.mkdir_p(inside.first) if create
      else
        writable_directory(inside.first, directory, create: create)
      end
      open_file(path, flags, perm, &block)
    end

    # Read a host-configured file: below an index directory by
    # {.read_if_present}, elsewhere by the caller's own block.
    #
    # @param index_dirs (see .host_index_directory)
    # @param path [String, Pathname]
    # @yieldreturn [String, nil] the caller's read, for a file outside every index directory
    # @return [String, nil]
    # @raise [Refused] below an index directory, for anything but absence
    def read_host_file_if_present(index_dirs, path)
      inside = host_index_path(index_dirs, path)
      inside ? read_if_present(*inside) : yield
    end

    # @return [String, nil] '.' for the root itself
    def index_relative_directory(root, directory)
      [[root, directory], [existing_realpath(root), existing_realpath(directory)]].each do |base, dir|
        next unless base && dir
        return '.' if dir == base
        return dir.delete_prefix("#{base}/") if dir.start_with?("#{base}/")
      end
      nil
    end

    def existing_realpath(path)
      File.realpath(path)
    rescue SystemCallError
      nil
    end
    private_class_method :index_relative_directory, :existing_realpath
  end
end
