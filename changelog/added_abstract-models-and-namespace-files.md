- Extract application-owned `abstract_class = true` ActiveRecord models (such as `ApplicationRecord`) with
  `metadata.abstract_class = true` and subclass `:inheritance` edges without table introspection, and publish active
  `namespace_only` Ruby files in `dependency_graph.json`'s `namespace_files` map.
