# frozen_string_literal: true

require 'json'
require_relative 'index_file'

module Woods
  # One read of a published unit file that trusts nothing in the index
  # directory but the bytes of a regular file inside it. Shared by the Index
  # Server's reader ({MCP::IndexReader}) and {FlowAssembler}, which reads
  # unit files with no reader at hand (a precompute during extraction, the
  # `woods:flow` task).
  #
  # The file is opened without following a symlink and judged by its own
  # descriptor, its bytes must be valid UTF-8 before they are parsed, and
  # every failure is an IOError naming the file relative to the payload, so
  # an MCP tool answers `corrupt_artifact` and no message carries the bytes.
  # The path rules are {IndexFile}'s, with the payload as the root; the
  # messages keep the unit wording readers and specs already rely on.
  module UnitFileRead
    # Open flags for a unit file: {IndexFile::OPEN_FLAGS}.
    OPEN_FLAGS = IndexFile::OPEN_FLAGS

    module_function

    # Run one read of a unit file, raising IOError when the file is missing,
    # cannot be opened or will not parse. The message names the type
    # directory and the error class, never the file name, which is built
    # from an identifier. No cause is kept: a system error's message names
    # the absolute path, and a parse or encoding error's can quote the file's
    # bytes. An
    # IOError the block raises itself (a guard) passes through unchanged.
    #
    # @param dir [String] type directory, relative to the payload
    # @param _filename [String] unit file name, never named: it is built
    #   from an identifier _index.json lists
    # @return [Object] the block's value
    # @raise [IOError] when the read fails
    def guard(dir, _filename)
      yield
    rescue SystemCallError, JSON::ParserError, EncodingError => e
      problem = case e
                when Errno::ENOENT then 'missing'
                when Errno::ELOOP then 'symlink'
                when SystemCallError then 'unreadable'
                else 'malformed'
                end
      # The file name was built from an identifier _index.json lists: only the
      # type directory is named.
      raise IOError, "#{problem} unit file: #{dir}/ (#{e.class})", cause: IndexFile.failure_cause(e)
    end

    # The descriptor's bytes as UTF-8, independent of the process locale.
    # JSON parsers may accept invalid UTF-8 verbatim, so the bytes are
    # validated before parsing instead of replacing malformed source bytes.
    #
    # @param file [File] a unit file opened with {OPEN_FLAGS}
    # @param dir [String] type directory, for the message
    # @param _filename [String] unit file name, never named (see {.guard})
    # @return [String] valid UTF-8 content
    # @raise [IOError] when the bytes are not valid UTF-8
    def content(file, dir, _filename)
      text = file.binmode.read.force_encoding(Encoding::UTF_8)
      raise IOError, "invalid UTF-8 in unit file: #{dir}/" unless text.valid_encoding?

      text
    end

    # Read and parse the unit file +filename+ in +dir+ of +payload_dir+ and
    # check that its body names +identifier+.
    #
    # @param payload_dir [String] the payload the unit file belongs to
    # @param dir [String] type directory, relative to +payload_dir+
    # @param filename [String] unit file name
    # @param identifier [String] the identifier the body must name
    # @param symbolize_names [Boolean] parse keys as symbols
    # @return [Hash] the parsed unit
    # @raise [IOError] when the type directory or the unit file is a symlink,
    #   the file is not a regular file, is missing, unreadable, not UTF-8 or
    #   will not parse, or its body names another identifier
    def read(payload_dir, dir, filename, identifier:, symbolize_names: false)
      data = guard(dir, filename) do
        IndexFile.open(payload_dir, File.join(dir, filename)) do |file|
          Woods::IndexFile.parse_json(content(file, dir, filename), "#{dir}/#{filename}",
                                      symbolize_names: symbolize_names, expect: Hash)
        end
      rescue IndexFile::Refused => e
        raise IOError, refusal_message(e, dir, filename), cause: nil
      end
      key = symbolize_names ? :identifier : 'identifier'
      raise IOError, "unit identity mismatch: #{dir}/" unless data.is_a?(Hash) && data[key] == identifier

      data
    end

    # @param refusal [IndexFile::Refused]
    # @return [String] the unit wording for an {IndexFile} refusal
    def refusal_message(refusal, dir, _filename)
      case refusal.reason
      when :symlink
        refusal.relative == dir ? "symlink unit directory: #{dir}" : "symlink unit file: #{dir}/"
      when :missing then "missing unit file: #{dir}/"
      when :unreadable then "unreadable unit file: #{dir}/"
      when :non_regular, :non_directory then "non-regular unit file: #{dir}/"
      else "unsafe unit file path: #{refusal.message}"
      end
    end
  end
end
