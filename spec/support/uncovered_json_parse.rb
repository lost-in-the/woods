# frozen_string_literal: true

require 'prism'

# Finds each JSON.parse in a Ruby file that no rescue in its own method
# covers for a parse error, leaving out a round trip of JSON.generate.
class UncoveredJsonParse
  COVERING = %w[JSON::ParserError JSON::JSONError StandardError].freeze
  # The anchor of a parse outside any method (a constant, a script body).
  OUTSIDE = '(outside a method)'

  # @param path [String]
  # @return [Array<Integer>] line numbers
  def self.lines(path)
    sites(path).map(&:first)
  end

  # @param path [String]
  # @return [Array<Array(Integer, String)>] line number and enclosing method name
  def self.sites(path)
    new.tap { |finder| finder.walk(Prism.parse(File.read(path)).value, false, OUTSIDE) }.hits
  end

  attr_reader :hits

  def initialize
    @hits = []
  end

  def walk(node, covered, method)
    return unless node
    return walk_begin(node, covered, method) if node.is_a?(Prism::BeginNode) && covering?(node.rescue_clause)
    return walk_modifier(node, covered, method) if node.is_a?(Prism::RescueModifierNode)
    return visit(node, false, node.name.to_s) if node.is_a?(Prism::DefNode)
    return visit(node, false, "task #{task_name(node)}") if rake_task?(node)

    visit(node, covered, method)
  end

  private

  # A rake `task :name do ... end` block is its own anchor, as a method is.
  def rake_task?(node)
    node.is_a?(Prism::CallNode) && node.name == :task && node.receiver.nil? && node.block
  end

  def task_name(node)
    first = node.arguments&.arguments&.first
    first = first.elements.first&.key if first.is_a?(Prism::KeywordHashNode)
    first.respond_to?(:unescaped) ? first.unescaped : first&.slice
  end

  def visit(node, covered, method)
    @hits << [node.location.start_line, method] if !covered && json_parse?(node)
    node.compact_child_nodes.each { |child| walk(child, covered, method) }
  end

  def walk_begin(node, covered, method)
    walk(node.statements, true, method)
    [node.rescue_clause, node.else_clause, node.ensure_clause].each { |child| walk(child, covered, method) }
  end

  def walk_modifier(node, covered, method)
    walk(node.expression, true, method)
    walk(node.rescue_expression, covered, method)
  end

  def covering?(clause)
    while clause
      names = clause.exceptions.map(&:slice)
      return true if names.empty? || !(names & COVERING).empty?

      clause = clause.subsequent
    end
    false
  end

  def json_parse?(node)
    return false unless node.is_a?(Prism::CallNode) && node.name == :parse && node.receiver&.slice == 'JSON'

    !generated?(node.arguments&.arguments&.first)
  end

  def generated?(argument)
    argument.is_a?(Prism::CallNode) && argument.name == :generate && argument.receiver&.slice == 'JSON'
  end
end

# Finds each IndexFile.parse_json call that does not state the top-level
# shape it needs (`expect: Hash` or `expect: Array`), with its method.
class UnstatedShape
  # @param path [String]
  # @return [Array<Array(Integer, String)>] line number and enclosing method name
  def self.sites(path)
    new.tap { |finder| finder.walk(Prism.parse(File.read(path)).value, UncoveredJsonParse::OUTSIDE) }.hits
  end

  attr_reader :hits

  def initialize
    @hits = []
  end

  def walk(node, method)
    return unless node

    method = node.name.to_s if node.is_a?(Prism::DefNode)
    @hits << [node.location.start_line, method] if unstated?(node)
    node.compact_child_nodes.each { |child| walk(child, method) }
  end

  private

  def unstated?(node)
    helper_call?(node) && !node.arguments&.arguments&.any? { |argument| stated?(argument) }
  end

  def helper_call?(node)
    node.is_a?(Prism::CallNode) && node.name == :parse_json && node.receiver&.slice.to_s.end_with?('IndexFile')
  end

  def stated?(argument)
    argument.is_a?(Prism::KeywordHashNode) && argument.elements.any? { |pair| pair.key.slice == 'expect:' }
  end
end

# Finds each JSON.parse in a Ruby file, covered by a rescue or not, leaving
# out a round trip of JSON.generate: what an index-side file is read through
# must be IndexFile.parse_json, which states the shape it needs.
class RawJsonParse < UncoveredJsonParse
  private

  def visit(node, _covered, method)
    super(node, false, method)
  end
end
