---
name: woods-mcp-config
description: >-
  Connect or reconfigure a Woods Index MCP server for Claude Code, Codex, Antigravity, Grok Build,
  or another stdio/HTTP MCP client (host, Docker Compose, or worktrees). Use only when wiring or
  changing MCP config; skip if woods_status is already responding normally.
---

# Woods MCP configuration

Configure the **Index Server only** (16 packaged tools on Woods 2.2.0; 14 on 2.1.0, which lacks
`path` and `diagram`). The Console MCP server was removed in Woods 2.2.0 — never configure it on
any version; if an existing client file still has a Console entry, offer `woods-console-disable`.

## Preflight

Run these read-only checks directly without asking approval:

```bash
bundle info woods
bin/rails woods:validate
bin/rails woods:stats
```

Record before editing:
- installed Woods version (operate only on capabilities that version provides; `--checkout` and
  `--await-index` require Woods `>= 2.2.0`),
- target MCP client(s): Claude Code, Codex, Antigravity, Grok Build, or generic stdio/HTTP,
- host bundle vs. Docker Compose container execution, and which filesystem holds the bundle and
  `tmp/woods/`.

Note: `woods-mcp` does not load Rails initializers. Settings for the MCP process itself (such as
`WOODS_RETRIEVAL_MODE=lexical`, `WOODS_RETRIEVAL_MODE=hybrid_ltr`, `WOODS_SOURCE_ROOT`, or
`WOODS_SEARCH_MAX_SCAN`) must be placed in the MCP server's own `env`.
Before configuring `hybrid_ltr`, check that the installed gem accepts `:hybrid_ltr` in the server bundle.
Run the [hybrid LTR capability check](references/http-and-retrieval.md).
For Git checkouts, record the revision and loaded gem path.

## Default host launch (Woods 2.2+)

Prefer the path-free launcher so one committed config works across checkouts and worktrees:

```bash
bundle exec woods-mcp-start --checkout --await-index
```

- `--checkout` resolves `tmp/woods` inside the active checkout and refuses a mismatched checkout's
  index unless `--allow-mismatch` / `WOODS_MCP_ALLOW_MISMATCH=1` is passed.
- `--await-index` allows the server to start before the first index exists (returning retryable
  `building` answers until published).
- Before Woods `2.2.0`, `--checkout` is treated as a literal path — pass `./tmp/woods` with an
  explicit `cwd` (and keep machine-local paths uncommitted).

## On-demand references

Read only the reference matching the user's setup:
- **Client-specific config shapes** (Claude Code `.mcp.json` & `woods-agent-config`, Codex
  `.codex/config.toml`, Antigravity `.agents/mcp_config.json`, Grok Build `.grok/config.toml` /
  `grok mcp add` + xAI API note): read [references/clients.md](references/clients.md).
- **Docker Compose containers, linked worktrees, reload locks, `:local` restart, and cross-host
  watcher heartbeats:** read [references/docker-and-worktrees.md](references/docker-and-worktrees.md).
- **HTTP transport, origin policy, `WOODS_RETRIEVAL_MODE` (`lexical` / `hybrid_ltr`), and
  `WOODS_SOURCE_ROOT`:** read [references/http-and-retrieval.md](references/http-and-retrieval.md).

## Verify

Complete verification through the real client before concluding:

1. Reconnect through the target MCP client so it performs normal protocol negotiation (leave
   `MCP_PROTOCOL_VERSION` unset by default; the server supports both modern discovery and legacy
   `initialize`).
2. Call `woods_status`, `search`, and `lookup` through the client (never rely on a raw JSON-RPC
   probe alone).
3. Confirm `identity.client_matches` is not `false` (Woods 2.2+), `index.woods_version` matches
   `server.version` when reported, and if semantic retrieval is configured, verify
   `retriever.corpus` separately from structural `ready`.

MCP registration does not start `woods:watch` — configure automatic maintenance separately via
`woods-setup` if wanted.

Canonical guide: [MCP_SERVERS.md](https://github.com/lost-in-the/woods/blob/v2.2.0/docs/MCP_SERVERS.md).
