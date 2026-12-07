---
name: woods-diagnose
description: >-
  Diagnose Woods failures layer by layer (Rails boot, watcher, published index, MCP connection,
  source freshness, retrieval, or Woods Map) without changing files until the failing layer is
  identified. Use only when something fails or looks stale; skip for healthy setups.
---

# Woods diagnosis

Change nothing until the first failing layer is isolated. Run all read-only preflight and layer
checks below directly without asking approval, and handle single-layer checks in this session
rather than spawning subagents; ask before modifying files or state. Diagnose strictly against
the recorded installed version — installing this plugin does not upgrade Woods.

## Preflight

```bash
bundle info woods
git status --short --branch
```

For Git/path bundles, also record the locked revision and loaded gem path.

## Layered diagnostic sequence

Run layers in order and stop at the first failing layer (use the app's Docker Compose prefix when
Rails runs in a container):

### Layer 1 — Rails boot & extraction / watcher
```bash
bundle exec rails runner 'puts Rails.application.class.name'
bundle exec rails runner 'Rails.application.eager_load!; puts "eager load ok"'
```
Fix application boot or eager-load errors before debugging Woods. If boot stops with
`The Woods Console MCP server was removed in Woods 2.2.0`, switch to `woods-console-disable`
(never repair or re-enable Console on any version).

→ For watcher exits (`75`), Puma guards, dead-container claims, missing edits, extraction
failures, or `session_trace` ambiguity, read [references/rails-and-watch.md](references/rails-and-watch.md).

### Layer 2 — Published index & validation
```bash
bin/rails woods:validate
bin/rails woods:stats
```
Woods tasks read `generation.json`; do not expect `manifest.json` at the output root. If missing
or stale, pick the narrowest recovery (`woods:incremental` for known edits; full `woods:extract`
for upgrades, drift, or missing baseline). Never hand-edit `generation.json` or derived graphs.

→ For v1→v2 writer refusals, collisions, semantic validation errors, writer lock fencing, Git /
worktree metadata, retention pins, or Obsidian/Unblocked export conflicts, read
[references/published-index.md](references/published-index.md).

### Layer 3 — MCP process, path, tools & source freshness
Test the configured launcher manually to read stderr (e.g. `bundle exec woods-mcp-start ./tmp/woods`
or the container `docker compose exec -T ...` command), then reconnect through the MCP client and
call `woods_status`.

- Expect 16 packaged Index tools on Woods `2.2.0` (14 on `2.1.0`; `2.2.0` adds `path` and
  `diagram`). Conditional schemas require custom wiring.
- On Woods `2.2.0+`, a missing gem dependency in `exe/woods-mcp` prints one
  `[woods-mcp] LoadError:` diagnostic line with Ruby path, Woods version, and gem root (exit `2`).
- Check `woods_status.hydration.state` (`warming` is transient), `woods_status.identity`
  (`client_matches`, `index_build_mismatch`), and `index.source_freshness`.

→ For MCP startup/encoding errors, GraphQL/type `lookup` errors, deferred refresh hooks, partial
search/traversal budgets, or relocated-root freshness (`root_rejected`, `map_source_root`,
`source_manifest_too_large`), read [references/mcp-and-freshness.md](references/mcp-and-freshness.md).

### Layer 4 — Retrieval & storage (only when structural tools work)
Check `woods_status.retriever.mode` and `retriever.corpus` before assuming embeddings exist
(structural `ready` does not verify semantic data; `null` counts mean unknown, not zero).

→ For `empty_index`, lexical mode, OpenAI/Ollama/pgvector/SQLite mismatches, `WOODS_ALLOW_PURGE`,
or restored snapshots, read [references/retrieval-and-storage.md](references/retrieval-and-storage.md).

### Layer 5 — Woods Map (only when mounted)
Verify `WoodsMap.configuration.index_dir` matches `Woods.configuration.output_dir`, remote auth
policy satisfies fail-closed checks (`403` beyond loopback is intentional without auth), and
`bundle info woods` satisfies `>= 2.2.0, < 2.3.0.a`. See the `woods-map` skill for full details.

## Report

Finish isolating the failing layer and verify every claim with observed command output before
concluding. Write a self-contained report for a low-context reader with:
1. the first failing layer and exact commands/evidence observed,
2. root-cause hypothesis,
3. whether any file was modified (must be none during diagnosis),
4. the smallest next action (if a fix is approved, change one thing and rerun the failing check).

Canonical guide: [TROUBLESHOOTING.md](https://github.com/lost-in-the/woods/blob/v2.2.0/docs/TROUBLESHOOTING.md).
