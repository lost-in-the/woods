# frozen_string_literal: true

require 'fileutils'
require 'pathname'

module Woods
  # The directory half of {IndexFile}: resolving a directory to read below,
  # and checking one before anything is created or written in it.
  module IndexFile
    module_function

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
    rescue SystemCallError => e
      raise Refused.new(:unreadable, clean, e.class.name), cause: nil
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
    rescue SystemCallError => e
      raise Refused.new(:unreadable, clean, e.class.name), cause: nil
    end

    # @return [Boolean] false when nothing is at +path+ (the rest is created)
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

    private_class_method :writable_component?, :contained_component!
  end
end
