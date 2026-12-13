# frozen_string_literal: true

require 'json'

module Woods
  # Single-file forms of {IndexFile}, for a file that sits directly in a
  # known directory (the index root's own records: generation.json, locks,
  # state and sync files, or an operator-configured log). Only the final
  # component is judged, so the directory itself may be a link.
  module IndexFile
    module_function

    # @param path [String, Pathname]
    # @return [String] UTF-8 content
    # @raise [Refused]
    def read_file(path)
      read(File.dirname(path.to_s), File.basename(path.to_s))
    end

    # @param path [String, Pathname]
    # @return [String, nil] nil when nothing, not even a link, is there
    # @raise [Refused] for anything but absence
    def read_file_if_present(path)
      read_if_present(File.dirname(path.to_s), File.basename(path.to_s))
    end

    # Open a file by name, creating it if +flags+ say so, but never through
    # a final-component symlink, and only when the opened descriptor is a
    # regular file. Opened for writing, it must also have no other name: an
    # append or in-place write through a hard link would change that other
    # name's content. A read-only open accepts a hard-linked file (seeded
    # payloads share their files with the previous generation).
    #
    # @param path [String, Pathname]
    # @param flags [Integer] File::WRONLY / RDWR / APPEND / CREAT ...
    # @param perm [Integer, nil] mode for a created file
    # @yieldparam file [File]
    # @return [Object] the block's value, or the open File without a block
    # @raise [Refused] when the path is a symlink or not a regular file, or
    #   a hard-linked file opened for writing
    def open_file(path, flags, perm = nil, &block)
      relative = File.basename(path.to_s)
      truncate = flags.anybits?(File::TRUNC)
      open_flags = (flags & ~File::TRUNC) | File::NOFOLLOW | File::NONBLOCK
      # rubocop:disable-next Style/FileOpen -- blockless callers hold the descriptor as a lock
      file = File.open(path.to_s, open_flags, *[perm].compact)
      problem = descriptor_problem(file.stat, flags)
      if problem
        file.close
        raise Refused.new(problem, relative)
      end
      file.truncate(0) if truncate
      block ? file_block(file, &block) : file
    rescue Errno::ELOOP
      raise Refused.new(:symlink, relative), cause: nil
    rescue Errno::ENXIO
      raise Refused.new(:non_regular, relative), cause: nil
    end

    WRITE_FLAGS = File::WRONLY | File::RDWR | File::APPEND | File::TRUNC
    private_constant :WRITE_FLAGS

    # @return [Symbol, nil] the refusal for an opened descriptor, or nil
    def descriptor_problem(stat, flags)
      return :non_regular unless stat.file?

      :hard_link if flags.anybits?(WRITE_FLAGS) && stat.nlink > 1
    end
    private_class_method :descriptor_problem

    # Parse an index file's JSON. A parse error is raised again as a parse
    # error with a message of Woods' own (the file and the error class) and
    # no cause: the parser's message can quote the file's bytes, and an
    # unrescued error reaches whatever prints it (rake, an MCP SDK log).
    # A caller that indexes or iterates the result names the top-level shape
    # it needs: a well-formed file of another shape is refused the same way,
    # before any method is called on it (an error about the wrong receiver
    # can quote it).
    #
    # @param text [String] the file's content
    # @param name [String, Pathname] the index-relative file name, never an absolute path
    # @param options [Hash] passed to JSON.parse
    # @param expect [Class, nil] Hash or Array, the top-level value required
    # @return [Object]
    # @raise [JSON::ParserError]
    def parse_json(text, name, expect: nil, **options)
      data = parse_json_text(text, name, **options)
      return data if expect.nil? || data.is_a?(expect)

      shape = expect == Array ? 'array' : 'object'
      raise JSON::ParserError, "#{name} is not a JSON #{shape} (JSON::ParserError)", cause: nil
    end

    def parse_json_text(text, name, **options)
      JSON.parse(text, **options)
    rescue JSON::ParserError => e
      raise JSON::ParserError, "#{name} does not parse (#{e.class})", cause: nil
    end
    private_class_method :parse_json_text

    # What a reader may say about a failed read of an index file. A parse
    # or encoding error's own message can quote the file's bytes, and a
    # system error's names a path that can hold a name read from an index
    # file, so only their class is given; any other error's message names no
    # more than the reader chose to.
    #
    # @param error [Exception]
    # @param on [String, nil] a Woods-fixed, index-relative name the caller
    #   was working on (generation.json, a lock file, a type directory), named
    #   after a system error's class; never a name built from an index value
    # @return [String]
    def failure_detail(error, on: nil)
      quotes_bytes?(error) ? class_on(error, on) : redact_message(error.message)
    end

    # The cause a reader keeps for a failed read: none for a parse, encoding
    # or system error (their messages can quote file bytes or a path built
    # from them), a refusal, or an error whose message held credentials that
    # redaction replaced; any other error is kept.
    #
    # @param error [Exception]
    # @return [Exception, nil]
    def failure_cause(error)
      return nil if quotes_bytes?(error) || error.is_a?(Refused)
      return nil if redacted?(error.message)

      error
    end

    # How a failure is reported, to a log or a client: +Class: message+, or
    # the class alone for a parse, encoding or system error (see
    # {.failure_detail}).
    #
    # @param error [Exception]
    # @param on (see .failure_detail)
    # @return [String]
    def failure_summary(error, on: nil)
      quotes_bytes?(error) ? class_on(error, on) : "#{error.class}: #{redact_message(error.message)}"
    end

    def redact_message(message)
      return message unless defined?(Woods::DiagnosticRedaction)

      Woods::DiagnosticRedaction.redact(message)
    end
    private_class_method :redact_message

    def redacted?(message)
      return false unless defined?(Woods::DiagnosticRedaction)

      Woods::DiagnosticRedaction.redact(message) != message.to_s
    end
    private_class_method :redacted?

    # The class of +error+, and for a system error the fixed name it was on.
    def class_on(error, on)
      on && error.is_a?(SystemCallError) ? "#{error.class} on #{on}" : error.class.name
    end
    private_class_method :class_on

    # How a failure is reported where Woods cannot vouch for its message: in
    # woods_status, a reload reason, a boot warning or a log line. Woods' own
    # errors, I/O errors (a refusal among them), system errors and load
    # errors are reported as {failure_summary}; any other error by its class
    # alone, since its message can carry a value read from a file.
    #
    # @param error [Exception]
    # @return [String]
    def reported_failure(error)
      own = [IOError, SystemCallError, ScriptError].any? { |kind| error.is_a?(kind) } ||
            (defined?(Woods::Error) && error.is_a?(Woods::Error))
      own ? failure_summary(error) : error.class.name
    end

    # A NoMethodError names its receiver (before Ruby 3.3 by its inspect),
    # which can be a value read from an index file of the wrong shape. A
    # system error names its path, which a reader may have built from a name
    # an index file holds (a unit file name from an identifier); the rescue
    # site cannot tell, so its message is never given.
    def quotes_bytes?(error)
      [JSON::ParserError, EncodingError, NoMethodError, SystemCallError].any? { |kind| error.is_a?(kind) }
    end
    private_class_method :quotes_bytes?

    def file_block(file)
      yield file
    ensure
      file.close unless file.closed?
    end
    private_class_method :file_block
  end
end
