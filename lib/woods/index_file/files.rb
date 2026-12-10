# frozen_string_literal: true

module Woods
  # Single-file forms of {IndexFile}, for a file opened by name in a
  # directory already judged (an append-only log, a state file). Only the
  # final component is judged here.
  module IndexFile
    # Open flags that write to the file in place.
    WRITE_FLAGS = File::WRONLY | File::RDWR | File::APPEND

    module_function

    # Open a file for writing by name, creating it if +flags+ say so, but
    # never through a final-component symlink, and only when the opened
    # descriptor is a regular file. Opened for writing (WRONLY, RDWR or
    # APPEND), it must also have a single name: an append or in-place write
    # through a hard link changes the other name's content. A read-only open
    # of a hard-linked file is allowed.
    #
    # @param path [String, Pathname]
    # @param flags [Integer] File::WRONLY / RDWR / APPEND / CREAT ...
    # @param perm [Integer, nil] mode for a created file
    # @yieldparam file [File]
    # @return [Object] the block's value
    # @raise [Refused] when the path is a symlink, not a regular file, or a
    #   hard-linked file opened for writing
    def open_file(path, flags, perm = nil)
      relative = File.basename(path.to_s)
      open_flags = (flags & ~File::TRUNC) | File::NOFOLLOW | File::NONBLOCK
      File.open(path.to_s, open_flags, *[perm].compact) do |file|
        validate_open_stat!(file.stat, flags, relative)
        file.truncate(0) if flags.anybits?(File::TRUNC)
        yield file
      end
    rescue Errno::ELOOP
      raise Refused.new(:symlink, relative), cause: nil
    rescue Errno::ENXIO
      raise Refused.new(:non_regular, relative), cause: nil
    end

    def validate_open_stat!(stat, flags, relative)
      raise Refused.new(:non_regular, relative) unless stat.file?
      raise Refused.new(:hard_link, relative) if stat.nlink > 1 && flags.anybits?(WRITE_FLAGS)
    end
    private_class_method :validate_open_stat!
  end
end
