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
  module AtomicFile
    module_function

    # Atomically write +content+ to +path+, creating parent directories.
    #
    # @param path [String, Pathname] destination path
    # @param content [String] file content
    # @return [void]
    def write(path, content)
      path = path.to_s
      FileUtils.mkdir_p(File.dirname(path))
      tmp = Tempfile.new('.woods-', File.dirname(path))
      # Binary mode so the content's bytes (e.g. UTF-8) are written verbatim
      # regardless of the process's default external encoding.
      tmp.binmode
      tmp.write(content)
      tmp.flush
      tmp.fsync
      tmp.close
      File.rename(tmp.path, path)
    rescue StandardError
      tmp&.close
      tmp&.unlink
      raise
    end

    # Read a regular UTF-8 artifact contained under +root+, refusing symlinks
    # and non-regular files at the opened file descriptor.
    #
    # +root+ itself may be a symlink; any symlinked subdirectory below +root+,
    # parent path escaping +root+, leaf symlink, or non-regular file raises {IOError}.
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
