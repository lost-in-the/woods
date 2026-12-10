# frozen_string_literal: true

require 'json'

module Woods
  # How {IndexFile} parses an index file and reports a failed read: a JSON
  # parser's message quotes the bytes it stopped at, so a parse or encoding
  # error is named by its class, never by its message.
  module IndexFile
    module_function

    # The top-level shapes {.parse_json} can require.
    SHAPES = { Hash => 'a JSON object', Array => 'a JSON array', String => 'a JSON string' }.freeze

    # Parse an index file's JSON. A parse error is raised again as a parse
    # error with a message of Woods' own (the file and the error class) and
    # no cause: the parser's message can quote the file's bytes, and an
    # unrescued error reaches whatever prints it (rake, the MCP SDK's error
    # response). A file that parses to a top-level value of another shape
    # than +expect+ raises the same error, naming the shape it should have.
    #
    # @param text [String] the file's content
    # @param name [String, Pathname] the index-relative file name, never an absolute path
    # @param expect [Class, nil] Hash or Array, or nil when the caller checks the shape itself
    # @param options [Hash] passed to JSON.parse
    # @return [Object]
    # @raise [JSON::ParserError] marked {OwnMessage}
    def parse_json(text, name, expect:, **options)
      value = begin
        JSON.parse(text, **options)
      rescue JSON::ParserError => e
        raise own_parse_error("#{name} does not parse (#{e.class})"), cause: nil
      end
      return value if expect.nil? || value.is_a?(expect)

      raise shape_error(name, expect), cause: nil
    end

    # The error for a value of the wrong shape: the same named parse error a
    # file that does not parse raises.
    #
    # @param name [String] the index-relative file, and the field within it
    # @param expect [Class] Hash or Array
    # @return [JSON::ParserError] marked {OwnMessage}
    def shape_error(name, expect)
      own_parse_error("#{name} is not #{SHAPES.fetch(expect)}")
    end

    # Errors that reading a well-formed index file of the wrong shape raises
    # (a String where an object belongs, an Array indexed by a key).
    UNEXPECTED_SHAPE = [NoMethodError, TypeError, KeyError].freeze

    # Run code that reads +name+'s parsed content. One of {UNEXPECTED_SHAPE}
    # raised there is raised again as the named parse error, giving the class
    # and the first source location in the gem's lib/: before Ruby 3.3 a
    # NoMethodError's message quotes its receiver, a value read from the file.
    #
    # @param name [String] what is being read, e.g. "models/_index.json" or "the index"
    # @return [Object] the block's value
    # @raise [JSON::ParserError] marked {OwnMessage}
    def reading(name)
      yield
    rescue *UNEXPECTED_SHAPE => e
      raise own_parse_error("#{name} is not shaped as Woods writes it (#{e.class}#{source_location(e)})"), cause: nil
    end

    GEM_LIB = File.expand_path('../..', __dir__)
    # The boundaries that catch the error, never where it was raised.
    BOUNDARY_FILES = %w[woods/index_file/parse.rb woods/tasks.rb].freeze
    private_constant :GEM_LIB, :BOUNDARY_FILES

    # @return [String] " at lib/<path>:<line>" for the first frame inside the
    #   gem's lib/ (a path relative to the gem root and a number), or ""
    def source_location(error)
      frame = Array(error.backtrace_locations).find do |location|
        path = location.absolute_path.to_s
        path.start_with?("#{GEM_LIB}/") && BOUNDARY_FILES.none? { |file| path.end_with?(file) }
      end
      frame ? " at #{frame.absolute_path.delete_prefix("#{File.dirname(GEM_LIB)}/")}:#{frame.lineno}" : ''
    end

    # @return [JSON::ParserError] marked {OwnMessage}
    def own_parse_error(message)
      JSON::ParserError.new(message).extend(OwnMessage)
    end

    # What a client may be told about an error: its message when Woods wrote
    # it ({OwnMessage}), its class otherwise.
    #
    # @param error [Exception]
    # @return [String]
    # @param file [String, nil] a Woods-fixed index-relative name (manifest.json,
    #   a type directory) the caller holds, named after a system error's
    #   class; never a name built from an index value
    def client_detail(error, file: nil)
      error.is_a?(OwnMessage) ? error.message : with_file(error.class.name, error, file)
    end

    # What a reader may say about a failed read of an index file. A parse
    # or encoding error's own message can quote the file's bytes, so only its
    # class is given; any other error's message names no more than the
    # reader chose to.
    #
    # @param error [Exception]
    # @return [String]
    # @param file [String, nil] see {.client_detail}
    def failure_detail(error, file: nil)
      quotes_bytes?(error) ? with_file(error.class.name, error, file) : error.message
    end

    # The cause a reader keeps for a failed read: none for an error whose
    # message can quote what it read ({.quotes_bytes?}, a system error's path
    # included) or for a refusal; any other error is kept.
    #
    # @param error [Exception]
    # @return [Exception, nil]
    def failure_cause(error)
      quotes_bytes?(error) || error.is_a?(Refused) ? nil : error
    end

    # How a failure is reported, to a log or a client: +Class: message+, or
    # the class alone for a parse or encoding error, whose message can quote
    # the bytes of the file it read.
    #
    # @param error [Exception]
    # @return [String]
    # @param file [String, nil] see {.client_detail}
    def failure_summary(error, file: nil)
      quotes_bytes?(error) ? with_file(error.class.name, error, file) : "#{error.class}: #{error.message}"
    end

    # @return [String] +text+, followed by " on <file>" for a system error
    #   when the caller names the Woods-fixed file it was working on
    def with_file(text, error, file)
      file && error.is_a?(SystemCallError) ? "#{text} on #{file}" : text
    end

    # @return [Boolean] whether +error+'s message can quote the bytes it
    #   read: a parse or encoding error's can; before Ruby 3.3 a NameError's
    #   (NoMethodError's) quotes its receiver, which can be a value read from
    #   a file; a system error's names its path, which can hold a file name
    #   built from an index value. A message Woods wrote ({OwnMessage}) quotes
    #   none of these.
    def quotes_bytes?(error)
      return false if error.is_a?(OwnMessage)

      [JSON::ParserError, EncodingError, NameError, SystemCallError].any? { |type| error.is_a?(type) }
    end
    private_class_method :quotes_bytes?, :own_parse_error, :with_file
  end
end
