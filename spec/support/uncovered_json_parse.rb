# frozen_string_literal: true

# Finds each JSON.parse in a Ruby file that no rescue in its own method
# covers for a parse error, leaving out a round trip of JSON.generate. Each
# site is named by its line and the method (or rake task) it sits in. With
# +rescues_cover: false+ a rescue covers nothing: every JSON.parse that is
# not a round trip is found.
class UncoveredJsonParse
  COVERING = %w[JSON::ParserError JSON::JSONError StandardError].freeze

  # A JSON.parse no rescue covers.
  Site = Struct.new(:line, :scope)

  # @param path [String] a Ruby source file (.rb, .rake or an executable)
  # @return [Array<Site>]
  def self.sites(path, rescues_cover: true)
    require 'prism'
    finder = new(rescues_cover: rescues_cover)
    finder.walk(Prism.parse(File.read(path)).value, false, '(top)')
    finder.hits
  end

  # @param path [String]
  # @return [Array<Integer>] line numbers
  def self.lines(path)
    sites(path).map(&:line)
  end

  attr_reader :hits

  def initialize(rescues_cover: true)
    @hits = []
    @rescues_cover = rescues_cover
  end

  def walk(node, covered, scope)
    return unless node
    return walk_rescued(node, covered, scope) if rescued?(node)
    return visit(node, false, node.name.to_s) if node.is_a?(Prism::DefNode)

    visit(node, covered, task_name(node) || scope)
  end

  private

  def rescued?(node)
    return false unless @rescues_cover

    (node.is_a?(Prism::BeginNode) && covering?(node.rescue_clause)) || node.is_a?(Prism::RescueModifierNode)
  end

  def walk_rescued(node, covered, scope)
    node.is_a?(Prism::BeginNode) ? walk_begin(node, covered, scope) : walk_modifier(node, covered, scope)
  end

  def visit(node, covered, scope)
    @hits << Site.new(node.location.start_line, scope) if !covered && json_parse?(node)
    node.compact_child_nodes.each { |child| walk(child, covered, scope) }
  end

  def walk_begin(node, covered, scope)
    walk(node.statements, true, scope)
    [node.rescue_clause, node.else_clause, node.ensure_clause].each { |child| walk(child, covered, scope) }
  end

  def walk_modifier(node, covered, scope)
    walk(node.expression, true, scope)
    walk(node.rescue_expression, covered, scope)
  end

  def covering?(clause)
    while clause
      names = clause.exceptions.map(&:slice)
      return true if names.empty? || (names & COVERING).any?

      clause = clause.subsequent
    end
    false
  end

  # The name of a rake task a `task` call with a block defines, as
  # `task:<name>`, or nil for any other node.
  def task_name(node)
    return unless node.is_a?(Prism::CallNode) && node.name == :task && node.receiver.nil? && node.block

    "task:#{task_label(node.arguments&.arguments&.first)}"
  end

  # @return [String, nil] a task's name from its first argument (+:name+ or +name: deps+)
  def task_label(first)
    first = first.elements.first&.key if first.is_a?(Prism::KeywordHashNode)
    first.respond_to?(:unescaped) ? first.unescaped : first&.slice
  end

  def json_parse?(node)
    return false unless node.is_a?(Prism::CallNode) && node.name == :parse && node.receiver&.slice == 'JSON'

    !generated?(node.arguments&.arguments&.first)
  end

  def generated?(argument)
    argument.is_a?(Prism::CallNode) && argument.name == :generate && argument.receiver&.slice == 'JSON'
  end
end
