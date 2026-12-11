# frozen_string_literal: true

require 'fileutils'

module Woods
  # Files whose path the host configures (a feedback or Console audit log, a
  # pipeline guard state file or lock, a session store's directory, a SQLite
  # metadata store). Below the index directory such a file is an index file
  # and follows every rule of {IndexFile}; anywhere else it is opened as
  # given, so a log at /dev/stdout, a device or a link outside the index
  # still works.
  module IndexFile
    module_function

    # The configured output directory, read now.
    #
    # @return [String, nil]
    def configured_index_dir
      return nil unless defined?(Woods.configuration) && Woods.configuration

      Woods.configuration.output_dir.to_s
    end

    # Where a host-configured file sits below one of the index directories:
    # its directory below it as written, or as resolved through real paths.
    #
    # @param index_dirs [String, Pathname, Array<String, Pathname, nil>, nil]
    # @param path [String, Pathname]
    # @return [Array(String, String), nil] the index root and the path below
    #   it, or nil when the file is outside every index directory
    def host_index_path(index_dirs, path)
      expanded = File.expand_path(path.to_s)
      Array(index_dirs).compact.map(&:to_s).reject(&:empty?).each do |index_dir|
        directory = index_relative_directory(File.expand_path(index_dir), File.dirname(expanded))
        next unless directory

        name = File.basename(expanded)
        return [index_dir, directory == '.' ? name : File.join(directory, name)]
      end
      nil
    end

    # Open a host-configured file. Below the index its directories must be
    # real ({.writable_directory}, created when +flags+ include CREAT) and it
    # is opened by {.open_file}; elsewhere it is opened as given.
    #
    # @param index_dirs (see .host_index_path)
    # @param path [String, Pathname]
    # @param flags [Integer]
    # @param perm [Integer, nil]
    # @yieldparam file [File]
    # @return [Object] the block's value
    # @raise [Refused] below the index, for a link or a file that is not regular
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

    # Read a host-configured file: below the index by {.read_if_present},
    # elsewhere by the caller's own block.
    #
    # @param index_dirs (see .host_index_path)
    # @param path [String, Pathname]
    # @yieldreturn [String, nil] the caller's read, for a file outside the index
    # @return [String, nil]
    # @raise [Refused] below the index, for anything but absence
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
