# frozen_string_literal: true

require 'fileutils'
require 'pathname'

module Woods
  # The write half of {IndexFile}'s directory rules: checking a directory
  # before anything is created or written in it.
  module IndexFile
    module_function

    # The directory a writer is about to create files in, checked first:
    # every component of +relative+ that exists must be a real directory, so
    # neither +mkdir_p+ nor a write, rename or removal follows a link below
    # the root. The root itself may be a link.
    #
    # +contained: true+ also accepts a link whose real path stays inside the
    # root, for the family whose reads accept one ({.contained_directory}):
    # the dump directories. A write never succeeds where the read of the
    # same file refuses. A dangling or looping link is refused in either
    # form. A component swapped between this check and the write is the same
    # accepted window as for reads.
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

    # A directory Woods places its own files in (a pipeline guard state
    # directory, a lock directory, a session store), judged wherever it is:
    # the directory itself must be a real directory, not a link, and is
    # created when missing. Its parent is the host's choice, as an index
    # root is.
    #
    # @param path [String, Pathname]
    # @param create [Boolean] create it when missing
    # @return [Pathname]
    # @raise [Refused] see {.writable_directory}
    def own_directory(path, create: true)
      expanded = File.expand_path(path.to_s)
      writable_directory(File.dirname(expanded), File.basename(expanded), create: create)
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
