# Woods Setup: Automatic Maintenance, Worktrees & Agent Hooks

Read this reference only when setting up `woods:watch`, linked worktrees, or opt-in agent hooks.

## 1. Automatic maintenance (one owner per index)

Offer one lifecycle owner within scope after checking `bundle exec woods-watch --help` and
`bin/rails generate woods:watch --help` (included in Woods `>= 2.0.0`):
- **Simple Rails dev:** Puma plugin (`bin/rails generate woods:watch --mode puma`, preview first;
  supports default `config/puma.rb`). Existing older Puma guards upgrade only via explicit
  `--operation update --mode puma`. Remove owned setup via the generator before a permanent
  downgrade; never hand-edit the receipt or managed block.
- **Foreman / Procfile:** wrap with `woods-watch` (never place bare `rails woods:watch` in
  Foreman — exit 75 stops the whole stack). Preserve `bin/dev`; never claim an unused Procfile is
  active.
- **Docker / Grove:** keep the existing external container supervisor and verify worktree/source/
  index alignment. For slow bind mounts, check `WOODS_WATCH_POLL_INTERVAL` (e.g. `2.5`). For a
  host reader inspecting a container daemon's shared index, check `WOODS_WATCH_TRUST_FOREIGN_HOST=1`
  (note the 15-minute crash-detection delay).
- **Interrupted installs:** preview `--operation recover --pretend` first; if an initializer blocks
  Rails boot, use the direct bundled Ruby recovery helper in
  [WATCH_DAEMON.md](https://github.com/lost-in-the/woods/blob/v2.2.0/docs/WATCH_DAEMON.md#managed-development-startup).
- Verify startup catch-up, one real edit, and a planned restart via MCP. Semantic vectors still
  require `woods:embed_incremental`.

## 2. Linked Git worktrees

Keep each worktree's index aligned with its own checkout, branch, and SHA. When mounting into a
container, preserve the complete shared `.git` layout at its original host path or set
`WOODS_GIT_DIR` to the worktree-specific subdirectory (never the shared root, which points at the
primary checkout's `HEAD`). See
[worktree mounts](https://github.com/lost-in-the/woods/blob/v2.2.0/docs/TROUBLESHOOTING.md#git-directory-mounts-for-linked-worktrees).

## 3. Opt-in agent hooks & context hints

Hooks require an existing index and explicit opt-in (`WOODS_HOOKS_ENABLED=1`; disable with
`WOODS_HOOKS_DISABLED=1`). Prefer `woods:watch` for sustained editing because hooks boot Rails
more often.

- **Refresh & SessionStart hooks:** Verify `woods:hook_refresh` and `woods:source_status` exist in
  the application bundle before enabling. Use `WOODS_HOOK_RAKE="docker compose exec -T app bundle
  exec rake"` for container-only bundles and `WOODS_OUTPUT` for non-default paths. The host needs
  Bash plus `jq` or Ruby. Failed/deferred events stay in `<output>/hook-pending/`; inspect
  `hook.log` and never delete pending events to hide failures.
- **Oversized source freshness (`unavailable` / `source_manifest_too_large`):** The code index stays
  usable; compare `unavailable.size_bytes` vs `limit_bytes` instead of repeating full extractions.
- **Optional context hints (`WOODS_HOOK_CONTEXT_ENABLED=1`):** Independent opt-in; verify
  `bundle exec woods-hook-context --help` first. Hints are bounded and advisory — silence is not
  proof of zero impact.
- **Explicit edit adapters:** Claude Code uses the plugin's `hooks/hooks.json`; OpenCode uses
  `plugin/hooks/woods-opencode.mjs`. Do not install native client hook registrations without user
  approval. See [CLIENT_HOOKS.md](https://github.com/lost-in-the/woods/blob/v2.2.0/docs/CLIENT_HOOKS.md)
  and [SOURCE_FRESHNESS.md](https://github.com/lost-in-the/woods/blob/v2.2.0/docs/SOURCE_FRESHNESS.md).
