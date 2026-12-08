# Woods Investigation: Verification Rules & Limits

Contents:
1. [Partial search answers](#1-partial-search-answers)
2. [Graph coverage, budgets, and `explain: true`](#2-graph-coverage-budgets-and-explain-true)
3. [`graph_analysis` pagination & volatile dependencies](#3-graph_analysis-pagination--volatile-dependencies)
4. [Lexical mode, scoping, and compact evidence](#4-lexical-mode-scoping-and-compact-evidence)
5. [Developing the Woods gem itself](#5-developing-the-woods-gem-itself)

---

## 1. Partial search answers

- `completeness.reason: exhausted` establishes an exact total for the requested query/index domain.
- `result_limit` means at least one additional match exists; `scan_budget` and `regex_timeout`
  leave totals unknown. Narrow `types`, use literal `exact_prefix`/`exact_suffix`, or avoid deep
  fields when `partial: true`.
- When a `source_code` or `metadata` search stops on `scan_budget`, zero results is not proof of
  absence. Check `scan.scanned_units` vs `scan.candidate_units` and ask the owner to raise
  `WOODS_SEARCH_MAX_SCAN` or narrow the query.
- Artifact errors (`unreadable_or_corrupt_source`) yield unknown completeness; run
  `woods:validate` rather than assuming absence.
- Reference: [search completeness](https://github.com/lost-in-the/woods/blob/v2.2.0/docs/MCP_SERVERS.md#search-completeness).

## 2. Graph coverage, budgets, and `explain: true`

- Dependency tools report published relationships, not exhaustive runtime call coverage. Zero
  dependents or test-only dependents do not prove no production callers exist; verify in source.
- On Woods 2.1+, constant-reference expansion publishes `code_reference` source evidence (not
  observed execution) and sweeps unclaimed `app/` Ruby files (`metadata.discovered_via`). On Woods
  2.2+, loaded modules extending `ActiveSupport::Concern` are published as `concern` units
  wherever they live, and `metadata.dynamic_dispatch` / `constant_registry` highlight indirect
  call paths.
- `total_is_exact: false` or `partial: true` (with `partial_reason`) means the traversal stopped
  on `max_nodes`/`max_edges`. Paging only walks the discovered prefix; narrow `depth`/`types`/`via`
  or raise a supported budget instead of claiming an exhaustive blast radius.
- `nodes_total` on a partial result is a root-inclusive lower bound, including on the last or empty
  page.
- Structured traversal payloads live in `structuredContent.data`; do not pass an unsupported
  `format` argument.
- With `explain: true` (verify tool schema first): follow shared `parent`/`edge_id` witnesses,
  separate direct edges from transitive impact, and treat `context: true` ancestors as page
  context. `typed_path_complete: true` means witness identities have unambiguous types, not
  exhaustive runtime coverage.
- References: [dependency graph coverage](https://github.com/lost-in-the/woods/blob/v2.2.0/docs/MCP_SERVERS.md#dependency-graph-coverage),
  [traversal budgets](https://github.com/lost-in-the/woods/blob/v2.2.0/docs/MCP_SERVERS.md#dependency-traversal-budgets),
  [traversal explanations](https://github.com/lost-in-the/woods/blob/v2.2.0/docs/MCP_SERVERS.md#traversal-explanations).

## 3. `graph_analysis` pagination & volatile dependencies

- Pass explicit `limit` and `offset` when paging `graph_analysis` (default 20 rows per section).
  Read `<section>_total` and `<section>_offset`; an empty later page does not mean zero findings,
  and totals reflect the published report array (which may already be capped at extraction time).
- For volatile dependencies, read `stats.volatile_dependency_count` before judging the top-20 list.
  A high-churn target can dominate unless `volatile_dependency_limit_per_target` is configured and
  re-extracted. Treat the list as review candidates, not an automatic gate.
- References: [graph-analysis pages](https://github.com/lost-in-the/woods/blob/v2.2.0/docs/MCP_SERVERS.md#graph-analysis-pages),
  [pipeline options](https://github.com/lost-in-the/woods/blob/v2.2.0/docs/CONFIGURATION_REFERENCE.md#pipeline-options).

## 4. Lexical mode, scoping, and compact evidence

- **Lexical mode (`woods_status.retriever.mode == "lexical"`):** Evaluates at most 20 eligible
  candidates before applying `budget` (never `limit`). Treat results as ranked discovery evidence,
  not exhaustive search, and verify key units with `lookup`.
- **Explicit scope (`packages`, `source_paths`):** Verify the connected tool's input schema first.
  Both `search` and `codebase_retrieve` apply scope before candidate limits; inspect
  `applied_scope` and broaden deliberately when cross-boundary callers matter.
- **Compact evidence (`evidence: "compact"` or `"outline"`):** Verify tool schema support first.
  Read omission/provenance fields and follow the returned typed, SHA-guarded `full_evidence` lookup
  before making load-bearing claims; published coordinates are not physical file offsets.
- **MCP initialization & context hints:** Supporting servers expose brief instructions on modern
  MCP negotiation (omitted on protocol `2024-11-05`). Context hooks (`WOODS_HOOK_CONTEXT_ENABLED=1`)
  are bounded and advisory — silence does not prove zero impact.
- References: [RETRIEVAL_GUIDE.md](https://github.com/lost-in-the/woods/blob/v2.2.0/docs/RETRIEVAL_GUIDE.md).

## 5. Developing the Woods gem itself

Inside a source checkout of `lost-in-the/woods`, read its `AGENTS.md` and check
`bin/rake -T woods:self`. Use `bin/rake woods:self_docs` (open `START_HERE.md`) and
`bin/rake "woods:self_impact[path]"` in ignored `tmp/` without starting MCP. Keep parse/unmapped
notices visible, treat `owner_expansion` as inference, select explicit retained baselines for
deleted paths, and follow [SELF_CONTEXT.md](https://github.com/lost-in-the/woods/blob/v2.2.0/docs/SELF_CONTEXT.md).
