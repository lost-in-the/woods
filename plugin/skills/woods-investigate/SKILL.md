---
name: woods-investigate
description: >-
  Investigate, review, audit, debug, or assess change impact in a Rails codebase using a connected
  Woods MCP index. Use for structural questions when Woods MCP tools are available; skip for
  initial gem setup, MCP connection issues, or broken indexes.
---

# Woods investigation

Woods provides runtime-accurate Rails structure (routes, schema, associations, callbacks, concerns,
dependencies, and request flows) extracted from the booted app. Query the index before broad file
reading or grep, then verify load-bearing claims in source files.

## Preflight

Run read-only MCP queries and source-file reads directly without asking approval. Handle routine
index lookups and single-unit traversals directly in this session rather than spawning subagents.

1. Call `woods_status` before relying on index results.
2. Require `ready` status, a current generation, and non-zero counts for the unit types you need.
   - On Woods 2.2+, confirm `identity.client_matches` is not `false` (otherwise the server is
     reading another checkout's index).
   - Treat `hydration.state: warming` (or a retryable `warming` answer from `codebase_retrieve`)
     as a short wait rather than an error.
3. If the index is missing, unhealthy, or predates the code under review, report the failing check
   and ask the owner to run `woods:incremental` or `woods:extract` instead of treating empty
   results as proof the code does not exist.
4. Use only tools advertised by the connected server's `tools/list` (16 packaged Index tools on
   Woods 2.2.0; 14 on 2.1.0, which lacks `path` and `diagram`). Do not assume Console tools exist:
   the Console MCP server was removed in Woods 2.2.0.

## Default workflow

Run independent read calls in parallel; keep dependent calls in order:

1. **Discover** (`search`): Use when the exact identifier is unknown. On Woods 2.2+, plain
   whitespace queries (e.g. `reports controller`) tokenize across camelCase, `::`, `_`, and path
   segments with AND semantics, rank by exact/prefix/centrality, and support `offset`/`limit`
   (regex and `exact_prefix`/`exact_suffix` remain available). Pass `types` when known.
2. **Inspect** (`lookup`): Fetch the exact identifier returned by `search` (never guess namespaced
   identifiers from filenames). On Woods 2.2+, `Owner#method` or `Owner.method` returns one method
   with its source provenance (`own`, `inherited_from`, concern) and `caveats`.
3. **Traverse** (`dependencies`, `dependents`, `trace_flow`, `path`): Start at depth 1–2 with
   filters before widening.
4. **Verify**: Read the returned source files for critical conclusions, especially across `static`
   hops or dynamic dispatch.

## Task routing

- **Code review / change impact:** `lookup` the changed unit, then `dependents` at depth 1 before
  going deeper. Quote `dependent_counts` headline and family counts as recorded dependents (and
  `at least` values as lower bounds), never as a guarantee of what will break. Pass
  `families: ["code"]` rather than `types` when you want only code dependents without dropping
  code reached through factories, migrations, or docs.
- **Architecture / audit:** Run `graph_analysis` (orphans, hubs, cycles, bridges, cross-database
  edges, volatile dependencies, undeclared package edges), `domain_clusters`, and `pagerank` in
  parallel.
- **Debugging / request behavior:** Locate the unit with `search` → `lookup`, then call
  `trace_flow` with `UnitIdentifier` or `UnitIdentifier#method` (bare `order` matches a unit, not
  a method). Inspect source for unexpanded receiverless calls.
- **Onboarding:** Run `structure` and `domain_clusters`, then follow the default workflow on
  high-PageRank units.
- **Shortest chain (`path`, Woods 2.2+):** Pass `from` and `to` to inspect hops, `via` labels, and
  the `Evidence:` weakest-hop grade (`reflected`, `verified`, `static`, `unknown`). Read source
  behind any `static` hop; only an exhaustive search with no path means no published path exists.
  When a `route_dispatch` hop (or `explain: true` traversal) carries `target_member`, read its
  action `name` and `resolution`: for `resolved`, follow `file`/`line` only when present; for
  `inherited_gem_action`, cite the recorded `owner` when available; for other resolution states
  (`implicit_render`, `dynamic_action`, `missing_action`, `unresolved_controller`, `unresolved`),
  do not invent a definition location, assume callback execution, or infer method units.
- **Conceptual / ranked discovery (`codebase_retrieve`):** Verify `woods_status.retriever.mode`
  and `retriever.corpus` first (structural `ready` does not guarantee embeddings exist). Bound
  responses with `budget` (not `limit`), then verify key units with `lookup`.

## On-demand references

Read [references/verification-and-limits.md](references/verification-and-limits.md) only when you
encounter:
- partial search results (`partial: true`, `scan_budget`, `regex_timeout`),
- budget-truncated traversals (`partial_reason`, `total_is_exact: false`, `explain: true`),
- `graph_analysis` pagination or volatile-dependency caps,
- lexical mode, `packages`/`source_paths` scoping, or `compact`/`outline` evidence,
- developing inside a checkout of the Woods gem itself (`woods:self_docs` / `woods:self_impact`).

## Handoff evidence

Verify load-bearing claims in source before concluding, and write a self-contained summary for a
low-context reader that includes:
- tools called and exact identifiers inspected,
- source file paths verified vs. inferred downstream impact,
- generation number, freshness/staleness notes, and `metadata.dynamic_dispatch` /
  `constant_registry` caveats when relevant,
- clickable Woods Map links (`/woods/units/:type/*identifier`, `/woods/impact?focus=...`, or
  `/woods/trail?entry=...&gen=N`) alongside the MCP generation when Woods Map is mounted.

Canonical guides: [AGENT_GUIDE.md](https://github.com/lost-in-the/woods/blob/v2.2.0/docs/AGENT_GUIDE.md),
[MCP_TOOL_COOKBOOK.md](https://github.com/lost-in-the/woods/blob/v2.2.0/docs/MCP_TOOL_COOKBOOK.md).
