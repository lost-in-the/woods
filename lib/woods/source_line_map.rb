# frozen_string_literal: true

module Woods
  # Maps a line of a unit's annotated `source_code` back to the line of the
  # file it was read from.
  #
  # Extractors prepend headers (routes, filters, schema, a type banner) and
  # insert commented concern blocks after the class line, so a line number
  # counted in `source_code` is offset from the file a reader opens. The map is
  # recorded while the file is still readable and stored in
  # `metadata[:source_line_map]` only when the two differ, so a unit whose
  # source is the file verbatim serializes as it always did.
  #
  # The map is a list of runs, `[annotated_start, original_start, length]`,
  # 1-based and ordered by `annotated_start`. Every line an annotation adds is
  # a comment or blank, so the code lines of the two texts are the same lines
  # in the same order and any in-order embedding pairs them correctly.
  module SourceLineMap
    module_function

    # @param original [String, nil] the file's content
    # @param annotated [String, nil] the unit's `source_code`
    # @return [Array<Array(Integer, Integer, Integer)>, nil] the runs, or nil
    #   when no line moved or the annotated text does not contain the file
    def build(original, annotated)
      return nil if original.nil? || annotated.nil?

      source = original.b.lines(chomp: true)
      composite = annotated.b.lines(chomp: true)
      return nil if source == composite

      pairs = embed(source, composite)
      return nil unless pairs

      runs = runs_of(pairs)
      runs.size == 1 && runs.first[0] == runs.first[1] ? nil : runs
    end

    # @param map [Array<Array(Integer, Integer, Integer)>, nil]
    # @param line [Integer, nil] a line of the annotated source
    # @return [Integer, nil] the file's line; +line+ itself without a map; nil
    #   for a line an annotation added
    def translate(map, line)
      return line if line.nil? || map.nil? || map.empty?

      start, original_start, length = run_before(map, line)
      start && line < start + length ? original_start + (line - start) : nil
    end

    # Invert an explicit map. Callers must separately prove identity when no
    # map exists; unlike #translate, absence never implies unchanged placement.
    # @param map [Array<Array<Integer>>, nil] proven annotated-to-original runs
    # @param line [Integer] an original source line
    # @return [Integer, nil] annotated line, or nil for absent/ambiguous placement
    def project(map, line)
      matches = Array(map).select { |_start, first, length| line >= first && line < first + length }
      return unless matches.one?

      start, first, = matches.first
      start + line - first
    end

    # Store the map for +unit+ in its metadata, or remove a stale one. A
    # missing map means either "no line moved" or "the file could not be
    # placed" (unreadable, or a slice of it), so the proven case is recorded
    # separately, on the unit only: {ExtractedUnit#source_identity_lines}.
    #
    # @param unit [Woods::ExtractedUnit] a unit whose source was read from
    #   `file_path`
    # @param root [String, nil] the directory a relative `file_path` is
    #   relative to
    # @return [void]
    def record(unit, root: nil)
      original = read(resolve_unit_path(unit.file_path, root))
      annotated = unit.source_code
      if identical_bytes?(original, annotated)
        unit.metadata.delete(:source_line_map)
        unit.source_identity_lines = line_count(original)
        return
      end

      map, identity = build_with_identity(original, annotated)
      map ? unit.metadata[:source_line_map] = map : unit.metadata.delete(:source_line_map)
      unit.source_identity_lines = identity
    end

    def resolve_unit_path(path, root)
      root && path.is_a?(String) ? File.expand_path(path, root) : path
    end

    def identical_bytes?(original, annotated)
      original && annotated && original.bytesize == annotated.bytesize && original.b == annotated.b
    end

    def line_count(text)
      return 0 if text.empty?

      bytes = text.b
      bytes.count("\n") + (bytes.end_with?("\n") ? 0 : 1)
    end

    def build_with_identity(original, annotated)
      return [nil, nil] if original.nil? || annotated.nil?

      source = original.b.lines(chomp: true)
      composite = annotated.b.lines(chomp: true)
      return [nil, source.size] if source == composite

      pairs = embed(source, composite)
      runs = pairs && runs_of(pairs)
      return [nil, prefix_identity_lines(source, composite)] if identity_runs?(runs)

      [runs, nil]
    end

    def identity_runs?(runs)
      runs.nil? || (runs.size == 1 && runs.first[0] == runs.first[1])
    end

    def prefix_identity_lines(source, composite)
      composite.first(source.size) == source ? source.size : nil
    end
    private_class_method :resolve_unit_path, :identical_bytes?, :identity_runs?, :prefix_identity_lines

    # @param original [String, nil] the file's content
    # @param annotated [String, nil] the unit's `source_code`
    # @return [Integer, nil] the file's line count when the annotated text
    #   starts with the whole file verbatim (anything after it is Woods'),
    #   so its first that-many lines are file lines; nil when not proven
    def identity_lines(original, annotated)
      return nil if original.nil? || annotated.nil?

      source = original.b.lines(chomp: true)
      annotated.b.lines(chomp: true).first(source.size) == source ? source.size : nil
    end

    # Latest-match embedding of every file line into the annotated lines,
    # walking both backwards. One pass: the annotated cursor only moves back.
    #
    # @return [Array<Array(Integer, Integer)>, nil] `[annotated, original]`
    #   line pairs in order, or nil when a file line has no place
    def embed(source, composite)
      cursor = composite.size - 1
      pairs = []
      (source.size - 1).downto(0) do |index|
        cursor -= 1 while cursor >= 0 && composite[cursor] != source[index]
        return nil if cursor.negative?

        pairs << [cursor + 1, index + 1]
        cursor -= 1
      end
      pairs.reverse!
    end

    # @return [Array<Array(Integer, Integer, Integer)>]
    def runs_of(pairs)
      pairs.each_with_object([]) do |(annotated, original), runs|
        last = runs.last
        if last && annotated == last[0] + last[2] && original == last[1] + last[2]
          last[2] += 1
        else
          runs << [annotated, original, 1]
        end
      end
    end

    # @return [Array(Integer, Integer, Integer), nil] the last run starting
    #   at or before +line+
    def run_before(map, line)
      after = map.bsearch_index { |run| run[0] > line } || map.size
      after.zero? ? nil : map[after - 1]
    end

    # @return [String, nil] the file's content scrubbed as SourceFile.read
    #   does, so an invalid byte changes only its own line; nil when it cannot
    #   be read
    def read(path)
      return nil unless path.is_a?(String) && File.file?(path)

      File.binread(path).force_encoding(Encoding::UTF_8).scrub
    rescue SystemCallError
      nil
    end

    private_class_method :embed, :runs_of, :run_before, :read, :line_count, :build_with_identity
  end
end
