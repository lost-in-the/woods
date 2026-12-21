- Enrich `DatabaseTableExtractor` with adapter-reported index clauses (`where`, `using`, `expression`, `include`,
  `orders`, `opclasses`, `type`, `comment`), column `auto_increment`/`virtual` flags, `check_constraints`, and
  `deferrable` foreign keys; enrich `ModelExtractor` with `virtual_attributes`, `stored_attributes`, runtime
  ActiveStorage `attachment_reflections`, partial/expression index headers, and foreign key actions, while guarding
  cross-generation `Impact::MetadataRisks#foreign_keys` comparisons.
