- Add tokenized multi-word, segment-aware (camelCase, `::`, `_`), and relative-path matching to index and MCP `search`,
  with deterministic exact > prefix > all-token identifier > path ranking, graph in-degree centrality tie-breaking,
  exact `total_matches` for typed in-memory identifier searches (`null` on legacy untyped summaries), and
  `offset`/`limit` pagination.
