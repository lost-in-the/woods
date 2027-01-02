- Reassemble flows in MCP `trace_flow` when the requested `depth` differs from the precomputed flow's `max_depth`,
  remove the hidden 20-edge cap on MCP `domain_clusters` boundary edges so `member_limit` and `boundary_edges_omitted`
  are accurate, and break tied `GraphAnalyzer#bridges` scores deterministically by identifier.
