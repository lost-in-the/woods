# frozen_string_literal: true

module Woods
  # Reads host-application source as UTF-8, whatever the process encoding.
  #
  # A bare `File.read` tags its result with `Encoding.default_external`. A
  # Rails boot sets that from `config.encoding` (UTF-8 by default), but code
  # that reads without the boot sees the locale's encoding instead: US-ASCII
  # under `LC_ALL=C`. So does a host whose `config.encoding` is not UTF-8.
  # A multibyte byte, an em dash in a comment, then makes the first regex or
  # Prism call raise, and the extractor's per-file rescue drops the unit.
  #
  # Ruby source is UTF-8 unless declared otherwise, so the read is pinned to
  # UTF-8. Bytes that are still not valid UTF-8 (a stray Latin-1 byte, almost
  # always in a comment or string) are scrubbed to U+FFFD: the unit survives
  # with one replaced character instead of being lost. This is the same
  # policy as {GemMapper} and {RubyAnalyzer}. Woods' own artifacts go through
  # {AtomicFile.read} instead.
  module SourceFile
    DEFAULT_MAX_BYTES = 10 * 1024 * 1024

    module_function

    # @param path [String, Pathname] host source file
    # @return [String] valid UTF-8 content
    # @raise [SystemCallError] when the file cannot be read, as File.read
    def read(path)
      source = File.read(path.to_s, encoding: Encoding::UTF_8)
      source.valid_encoding? ? source : source.scrub
    end

    # Read a host source file only when its real path stays inside +root+, it
    # is a regular file (never blocking on a FIFO), and its size does not
    # exceed +max_bytes+.
    #
    # @param path [String, Pathname] host source file
    # @param root [String, Pathname] application root directory
    # @param max_bytes [Integer] maximum byte size admitted
    # @return [String] valid UTF-8 content
    # @raise [IOError, SystemCallError] when the target escapes +root+, is not
    #   a regular file, exceeds +max_bytes+, or cannot be opened
    def read_contained(path, root:, max_bytes: DEFAULT_MAX_BYTES)
      target_real = resolve_inside_root(path, root)
      File.open(target_real, File::RDONLY | File::NONBLOCK) { |file| read_bounded_utf8(file, max_bytes) }
    end

    def resolve_inside_root(path, root)
      root_real = File.realpath(root.to_s)
      target_real = File.realpath(path.to_s)
      prefix = root_real.end_with?(File::SEPARATOR) ? root_real : "#{root_real}#{File::SEPARATOR}"
      raise IOError, 'source file resolves outside application root' unless target_real.start_with?(prefix)

      target_real
    end
    private_class_method :resolve_inside_root

    def read_bounded_utf8(file, max_bytes)
      stat = file.stat
      raise IOError, 'non-regular source file' unless stat.file?
      raise IOError, 'source file exceeds size limit' if stat.size > max_bytes

      bytes = file.binmode.read(max_bytes + 1)
      return +'' if bytes.nil?
      raise IOError, 'source file exceeds size limit' if bytes.bytesize > max_bytes

      source = bytes.force_encoding(Encoding::UTF_8)
      source.valid_encoding? ? source : source.scrub
    end
    private_class_method :read_bounded_utf8

    # @param path [String, Pathname] host source file
    # @return [Array<String>] valid UTF-8 lines, each with its line ending
    # @raise [SystemCallError] when the file cannot be read, as File.readlines
    def readlines(path)
      read(path).lines
    end
  end
end
