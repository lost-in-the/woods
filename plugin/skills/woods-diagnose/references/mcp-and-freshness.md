# Woods Diagnosis: MCP Process, Queries, Hooks & Source Freshness

Contents:
1. [MCP startup, paths, framing & hydration](#1-mcp-startup-paths-framing--hydration)
2. [Lookup, GraphQL & partial query answers](#2-lookup-graphql--partial-query-answers)
3. [Source-content freshness & relocated roots](#3-source-content-freshness--relocated-roots)
4. [Deferred refresh hooks & context hints](#4-deferred-refresh-hooks--context-hints)

---

## 1. MCP startup, paths, framing & hydration

- **`[woods-mcp] LoadError:` (exit 2, Woods 2.2+):** The wrapper launched a Ruby that lacks Woods'
  bundle dependencies. Check the printed `ruby=`, `woods=`, and `root=` fields and launch through
  the application bundle (`bundle exec woods-mcp-start`) or container.
- **`Could not resolve a published Woods index`:** Verify the index path visible to the MCP
  process (host path for host process; container path for `docker compose exec`). Resolution order:
  positional path → `WOODS_DIR` → `WOODS_OUTPUT`.
- **Checkout / build mismatch (Woods 2.2+):** `woods-mcp-start` refuses another checkout's index
  unless `--allow-mismatch` / `WOODS_MCP_ALLOW_MISMATCH=1` is intended. `index_build_mismatch`
  means the index was written by a different Woods version/build — re-extract with the installed
  build rather than treating it as corruption.
- **Warm-up (`hydration.state: warming`):** Woods 2.2 answers `initialize` before cache warm-up.
  Wait briefly or retry `codebase_retrieve` after `retry_after_seconds` when `status: warming` /
  `retryable: true`. `failed` names the warm-up error while serving continues.
- **Non-UTF-8 stdio frames:** On Woods 2.2+, invalid UTF-8 input returns JSON-RPC `-32700` plus
  one `[woods stdio] rejected frame` stderr line and keeps serving (older versions exit `1` with
  `EncodingError`). Fix the client/bridge either way.
- **Corrupt pipeline cooldown state:** Only applies to custom servers exposing `pipeline_repair`
  (not packaged `woods-mcp`); recover via `reset_cooldowns`. See
  [cooldown recovery](https://github.com/lost-in-the/woods/blob/v2.2.0/docs/TROUBLESHOOTING.md#corrupt-pipeline-cooldown-state).

## 2. Lookup, GraphQL & partial query answers

- **Unknown `lookup` type / ambiguity:** On Woods 2.2+, invalid `type` returns `invalid_params`
  with `accepted_types`, and untyped `lookup` on a multi-type identifier lists all types in
  `_meta.ambiguous_types`. Pass the concrete type from `search` (on `>= 2.1`, `type: "graphql"`
  resolves to the concrete subtype).
- **Missing GraphQL units:** Confirm the app boots and run full `woods:extract` on Woods `>= 2.1`
  (publishes schemas as `graphql_type` with `metadata.graphql_kind: "schema"`). A schema
  introspection error stops publication and keeps the prior generation active.
- **Partial search (`unreadable_or_corrupt_source`, `scan_budget`) or partial traversal:** Never
  treat empty partial results as proof of absence. Run `woods:validate` for unreadable units,
  narrow `types`/scope, or raise `WOODS_SEARCH_MAX_SCAN` / traversal budgets. Repeated
  `corrupt_artifact` errors require validation and restoration or fresh extraction. See
  [MCP_SERVERS.md](https://github.com/lost-in-the/woods/blob/v2.2.0/docs/MCP_SERVERS.md).

## 3. Source-content freshness & relocated roots

Inspect `woods_status.index.source_freshness` (`current`, `drifted`, `unknown`, `unavailable`):
- **`root_source: re_resolved` (Woods 2.2+):** When the recorded container root is absent on the
  host, Woods checks the owning checkout and hashes `config/application.rb` first to establish the
  identity tie.
  - `root_rejected: no_identity_match` + `map_source_root`: `config/application.rb` (or every
    captured file) differed or was absent. Set `WOODS_SOURCE_ROOT` or launch MCP inside the
    container — re-extracting records the same container root and will not fix this.
  - `application_checked: false` + `scan_time_budget` + `deep_check`: the 0.25s quick budget
    expired before reading the tie; retry once with `source_check: "deep"`.
- **`unavailable` (`source_manifest_too_large`):** The code index remains usable; inspect
  `unavailable.size_bytes` vs `limit_bytes` instead of repeating identical full captures.
- **`undecodable_source_path` / directory symlinks:** Invalid filename bytes leave freshness
  `unknown` — fix the filename in the checkout and re-extract. Woods `>= 2.1` supports contained
  directory symlinks while refusing cycles and external targets.
- **Identity key (`.source-inputs.key`):** Never print, commit, rotate blindly, or loosen
  permissions on the key; match `--output` / `WOODS_OUTPUT` with Rails configuration.
- Reference: [SOURCE_FRESHNESS.md](https://github.com/lost-in-the/woods/blob/v2.2.0/docs/SOURCE_FRESHNESS.md).

## 4. Deferred refresh hooks & context hints

- Inspect `<output>/hook.log` and `<output>/hook-pending/` (hook exit `0` does not prove refresh;
  status `75` means an active watcher deferred the batch). Preserve pending events; never delete
  them to hide failures.
- Under `LC_ALL=C` without `jq`, Woods `>= 2.1` includes the UTF-8 Ruby fallback.
- For `mkdir` fallback locks, check the recorded owner PID before manual removal.
- Context hints (`WOODS_HOOK_CONTEXT_ENABLED=1`) are independent of refresh hooks and advisory
  only; do not clear refresh queues when a hint times out. See
  [CLIENT_HOOKS.md](https://github.com/lost-in-the/woods/blob/v2.2.0/docs/CLIENT_HOOKS.md).
