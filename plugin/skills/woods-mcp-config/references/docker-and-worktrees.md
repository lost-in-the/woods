# Woods MCP: Docker Compose, Worktrees & Reload Behavior

Read this reference when Woods runs inside a container or linked Git worktrees.

## 1. Docker Compose launch

When Woods is installed only inside the application container, launch MCP through that container
and pass the container-visible index path. From Woods 2.2.0, `woods:install --mcp-config --mcp-service app --skip`
(or `woods-agent-config ... --mode compose --service app --container-root /app`) generates a
path-free container wrapper:

```json
{
  "mcpServers": {
    "woods": {
      "type": "stdio",
      "command": "sh",
      "args": [
        "-c",
        "if [ -n \"$CLAUDE_PROJECT_DIR\" ]; then cd \"$CLAUDE_PROJECT_DIR\" || exit 1; fi; id=\"$(test -f \"$(git rev-parse --show-toplevel 2>/dev/null)/.git\" && echo linked || echo main):$(git rev-parse --verify -q HEAD 2>/dev/null):$(git branch --show-current 2>/dev/null)\"; exec docker compose exec -T -e WOODS_MCP_CLIENT_ROOT_MAP=\"$WOODS_MCP_CLIENT_ROOT_MAP\" app bundle exec woods-mcp-start --checkout --await-index --client-root \"$PWD\" --client-identity \"$id\""
      ]
    }
  }
}
```

Adapt the same `sh -c ...` command for Codex/Grok TOML or Antigravity `.agents/mcp_config.json` (dropping
the `$CLAUDE_PROJECT_DIR` guard if the client already sets `cwd` to the checkout).

- `--client-root "$PWD"` lets the server refuse another checkout's index. When the host path does
  not resolve inside the container and `WOODS_MCP_CLIENT_ROOT_MAP` is unset, `--client-identity`
  compares worktree kind, `HEAD`, and branch; an agreeing identity warns once, while a mismatch is
  refused (`client_identity_differs`).
- Before Woods 2.2.0, use the explicit machine-local form:
  `docker compose exec -T app bundle exec woods-mcp /app/tmp/woods` with `"cwd": "/abs/host/app"`.
- A host-side launch against a container index requires a matching host bundle AND host-visible
  index directory.

## 2. Linked worktrees & identity checks

- Give each worktree its own index and Compose project name when running in Docker.
- Mount the complete shared `.git` at its original path or set `WOODS_GIT_DIR` to the worktree's
  own `.git/worktrees/<id>` directory (never the shared root). See
  [worktree mounts](https://github.com/lost-in-the/woods/blob/v2.2.0/docs/TROUBLESHOOTING.md#git-directory-mounts-for-linked-worktrees).
- `woods_status` summarizes sibling worktrees by state by default; pass `worktrees: "list"` for
  per-worktree entries.

## 3. Reload locks, `:local` restart & cross-host heartbeats

- Structural tools work on a read-only mount. Calling `reload` for in-memory semantic retrieval
  takes Woods' on-disk writer lock and needs write access to the index directory (otherwise reload
  degrades cleanly and keeps serving the prior generation).
- With the `:local` preset (snapshot vectors + SQLite metadata), `reload` returns degraded because
  the two stores cannot swap atomically — restart `woods-mcp` after `woods:embed`.
- When a host MCP server reads a container watcher's shared index, set
  `WOODS_WATCH_TRUST_FOREIGN_HOST=1` in the MCP process env so `woods_status.watch.alive` applies
  bounded freshness. See [cross-host liveness](https://github.com/lost-in-the/woods/blob/v2.2.0/docs/WATCH_DAEMON.md#cross-host-liveness).
