# frozen_string_literal: true

require_relative 'git_log'

module Woods
  # Per-file line counts and hunks for chosen commits (#804), from one `-U0`
  # patch walk over exactly those commits ({GitLog#patch_stream}). Each
  # file's hunks are `[start, length]` pairs in the commit's own coordinates,
  # old against the first parent and new in the commit, as git's hunk
  # headers give them. Binary files have no counts.
  class GitLineStats # rubocop:disable Metrics/ClassLength -- fast byte-dispatch patch parser with path filtering
    # One file of one commit.
    FileStats = Struct.new(:path, :additions, :deletions, :hunks, :more, keyword_init: true)

    DIFF = 'diff --git '.b
    HUNK = /\A@@ -(\d+)(?:,(\d+))? \+(\d+)(?:,(\d+))? @@/n
    ESCAPES = { 'a' => "\a", 'b' => "\b", 't' => "\t", 'n' => "\n", 'v' => "\v", 'f' => "\f", 'r' => "\r",
                '"' => '"', '\\' => '\\' }.freeze

    # @param root [String, Pathname] application root
    # @param hunks_per_file [Integer] hunks kept per file; the rest set `more`
    def initialize(root:, hunks_per_file:)
      @log = GitLog.new(root: root)
      @hunks_per_file = hunks_per_file
    end

    # @param shas [Array<String>]
    # @param only_paths [Set<String>, nil] optional binary repo-relative path filter
    # @yieldparam sha [String]
    # @yieldparam stats [FileStats] path as repository-relative bytes
    # @return [void]
    # @raise [GitLog::ReadError] on an incomplete or malformed walk
    def each_file(shas, only_paths: nil, &block)
      return if shas.empty?

      @log.patch_stream(shas, only_paths: only_paths) { |io| parse(io, only_paths: only_paths, &block) }
    end

    # Undo git's C-style quoting of a path (`"a\tb"`, `"\303\251.rb"`).
    #
    # @param text [String] binary
    # @return [String] binary
    def self.unquote(text)
      return text unless text.length >= 2 && text.start_with?('"') && text.end_with?('"')

      text[1...-1].b.gsub(/\\([0-7]{3}|.)/n) do
        code = Regexp.last_match(1)
        code.length == 3 ? code.to_i(8).chr : ESCAPES.fetch(code, code).b
      end
    end

    private

    def parse(io, only_paths: nil, &block)
      state = { sha: nil, file: nil, body: false, skip: false }
      while (line = io.gets)
        byte = line.getbyte(0)
        next if state[:body] && handled_body_byte?(state, byte, line)

        dispatch_structural_line(state, byte, line, only_paths: only_paths, &block)
      end
      flush(state, &block)
    end

    def handled_body_byte?(state, byte, line)
      case byte
      when 43 # '+'
        state[:file].additions += 1 unless state[:skip]
        true
      when 45 # '-'
        state[:file].deletions += 1 unless state[:skip]
        true
      when 64 # '@'
        handled_hunk_line?(state, line)
      else
        false
      end
    end

    def handled_hunk_line?(state, line)
      return true if state[:skip]

      match = HUNK.match(line)
      return false unless match

      add_hunk(state[:file], match)
      true
    end

    def dispatch_structural_line(state, byte, line, only_paths:, &block)
      if byte.zero?
        start_commit(state, line.chomp, &block)
      elsif byte == 100 && line.start_with?(DIFF)
        start_file(state, line.chomp, only_paths: only_paths, &block)
      elsif !state[:skip]
        record(state, line.chomp)
      end
    end

    def start_commit(state, line, &block)
      flush(state, &block)
      state[:sha] = line.delete_prefix("\0")
      state[:body] = false
      state[:skip] = false
      raise GitLog::ReadError, 'malformed patch commit header' unless state[:sha].match?(GitLog::SHA)
    end

    def start_file(state, line, only_paths: nil, &block)
      flush(state, &block)
      rest = line.byteslice(DIFF.bytesize..)
      path = header_path(rest)
      if only_paths && !rest.start_with?('"') && !only_paths.include?(path)
        state[:file] = nil
        state[:body] = true
        state[:skip] = true
        return
      end

      state[:file] = FileStats.new(path: path, additions: 0, deletions: 0, hunks: [], more: false)
      state[:body] = false
      state[:skip] = false
    end

    def flush(state)
      yield state[:sha], state[:file] if state[:file]
      state[:file] = nil
    end

    def record(state, line)
      file = state[:file]
      return unless file

      byte = line.getbyte(0)
      if byte == 64 && (match = HUNK.match(line))
        state[:body] = true
        add_hunk(file, match)
      elsif !state[:body]
        header(file, line)
      elsif byte == 43
        file.additions += 1
      elsif byte == 45
        file.deletions += 1
      end
    end

    # The lines between `diff --git` and the first hunk: exact paths, binary.
    def header(file, line)
      if line.start_with?('+++ b/'.b, '+++ "b/'.b)
        file.path = strip_prefix(self.class.unquote(line.byteslice(4..)), 'b/')
      elsif line.start_with?('--- a/'.b, '--- "a/'.b) && file.path.nil?
        file.path = strip_prefix(self.class.unquote(line.byteslice(4..)), 'a/')
      elsif line.start_with?('Binary files '.b)
        file.additions = nil
        file.deletions = nil
      end
    end

    def add_hunk(file, match)
      if file.hunks.size >= @hunks_per_file
        file.more = true
        return
      end

      file.hunks << { 'old' => [match[1].to_i, (match[2] || '1').to_i],
                      'new' => [match[3].to_i, (match[4] || '1').to_i] }
    end

    # `a/X b/X` with renames off: both halves name one path.
    def header_path(rest)
      if rest.start_with?('"')
        closing = closing_quote(rest)
        return strip_prefix(self.class.unquote(rest.byteslice(0..closing)), 'a/') if closing
      end
      half = (rest.bytesize - 1) / 2
      strip_prefix(rest.byteslice(0, half), 'a/')
    end

    def closing_quote(text)
      index = 1
      while index < text.bytesize
        return index if text.byteslice(index) == '"'

        index += text.byteslice(index) == '\\' ? 2 : 1
      end
      nil
    end

    def strip_prefix(path, prefix)
      path.b.delete_prefix(prefix.b)
    end
  end
end
