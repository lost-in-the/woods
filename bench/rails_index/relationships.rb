# frozen_string_literal: true

module RailsIndexBench
  # Trace typed edges, never identifier strings alone. The two paths for an
  # association can agree on a table pair without proving a column mapping.
  class Relationships
    def initialize(index)
      @reader = Woods::MCP::IndexReader.new(index)
    end

    def verify(count)
      count.times do |number|
        controller = unit('controller', "Items#{number}Controller")
        check_filters(controller)
        item = follow(controller, 'code_reference', 'model', "Item#{number}")
        post = follow(item, 'belongs_to', 'model', 'Post')
        follow(post, 'table', 'database_table', 'table:posts')
        table = follow(item, 'table', 'database_table', "table:items_#{number}")
        follow(table, 'foreign_key', 'database_table', 'table:posts')
      end
      # Comment belongs to Post but the fixture has no database constraint.
      comment = unit('model', 'Comment')
      follow(comment, 'belongs_to', 'model', 'Post')
      table = follow(comment, 'table', 'database_table', 'table:comments')
      raise 'invented constraint' if table.fetch('dependencies').any? { |dep| dep['via'] == 'foreign_key' }

      { route: route_path, matching_table_pairs: count, unconstrained: 'Comment -> Post' }
    end

    private

    def unit(type, identifier)
      @reader.find_unit(identifier, type: type) || raise("missing #{type} #{identifier}")
    end

    def follow(source, via, type, target)
      edge = source.fetch('dependencies').find { |dep| dep.values_at('via', 'type', 'target') == [via, type, target] }
      raise "missing #{via} edge from #{source.fetch('identifier')} to #{target}" unless edge

      unit(type, target)
    end

    def route_path
      current = unit('route', 'GET /posts')
      path = [current.fetch('identifier')]
      [%w[route_dispatch controller PostsController], %w[code_reference model Post],
       %w[table database_table table:posts]].each do |via, type, target|
        current = follow(current, via, type, target)
        path.push(via, current.fetch('identifier'))
      end
      path
    end

    def check_filters(controller)
      filters = controller.fetch('metadata').fetch('filters')
      %w[identify audit].each do |name|
        filter = filters.find { |entry| entry['filter'] == name }
        raise "wrong actions for #{name}" unless filter&.fetch('applies_to')&.sort == %w[edit show]
      end
    end
  end
end
