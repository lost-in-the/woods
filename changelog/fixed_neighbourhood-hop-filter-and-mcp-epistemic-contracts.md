- Filter `Diagrams::Neighbourhood` edges by `types` and `via` per hop during BFS so multi-hop diagrams no longer
  route through excluded hops into disconnected islands.
- Surface `filtered_total` on type-filtered `pagerank` MCP responses and `stale_candidates_skipped` in
  `codebase_retrieve` metadata/structured output when partial vector staleness drops ranked hits.
