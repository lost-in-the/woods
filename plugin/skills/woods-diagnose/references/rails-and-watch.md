# Woods Diagnosis: Rails Boot, Watchers & Extraction

Contents:
1. [Watcher setup & Puma plugin issues](#1-watcher-setup--puma-plugin-issues)
2. [Watch exit 75, dead containers & zombie PIDs](#2-watch-exit-75-dead-containers--zombie-pids)
3. [Missed edits, failed reconciliation & sibling failures](#3-missed-edits-failed-reconciliation--sibling-failures)
4. [Identity mismatches, cleaned dirs & session traces](#4-identity-mismatches-cleaned-dirs--session-traces)

---

## 1. Watcher setup & Puma plugin issues

- **Watcher setup cannot find installed Rails/gems:** Compare normal task discovery with
  preflight in the exact same container/env. Woods `>= 2.0.0` preserves `BUNDLE_PATH` and
  `BUNDLE_APP_CONFIG`; earlier Git builds stripped them. Record the loaded revision before changing
  Bundler settings. See [managed startup](https://github.com/lost-in-the/woods/blob/v2.2.0/docs/WATCH_DAEMON.md#managed-development-startup).
- **Puma cannot load the Woods plugin after switching branches:** Older generated guards checked
  only gem activation. On Woods `>= 2.0.0`, preview and apply
  `bin/rails generate woods:watch --operation update --mode puma` (repeating `setup` does not
  upgrade the guard; never hand-edit the directive or receipt).
- **Managed client config conflicts (`woods-agent-config`):** Keep `.woods-agent-config.json`
  receipts, use a real non-symlink temp directory for plan files, and use the supporting executable
  for update/removal rather than deleting receipts to bypass conflicts. See
  [managed configuration](https://github.com/lost-in-the/woods/blob/v2.2.0/docs/AGENT_SETUP.md#managed-claude-code-configuration).

## 2. Watch exit 75, dead containers & zombie PIDs

- **Repeated exit 75:** Raw `woods:watch` intentionally exits `75` on restart-trigger paths; a
  bare Foreman entry then stops the whole stack. Use `woods-watch` / Puma setup (`>= 2.0.0`) or a
  restart-capable supervisor, invoke the app's real `rails woods:watch` / `rake woods:watch`
  without a preceding `environment` task, and verify boot inputs are not mutating during startup.
  See [startup diagnosis](https://github.com/lost-in-the/woods/blob/v2.2.0/docs/TROUBLESHOOTING.md#watcher-startup-or-planned-restart-fails).
- **Managed watcher parks after its container disappeared:** On Woods `>= 2.1`, check
  `bundle exec woods-watch --help` for lease-based claim recovery against the exact claim token
  and a free lease. Never delete claim/lock sidecars manually or infer death from age alone, and
  keep `WOODS_WATCH_TRUST_FOREIGN_HOST=1` off the owner process.
- **Zombie watcher in a container without PID 1 reaping (no `tini`):** On Woods `2.2+`, Linux
  readers report zombie PIDs as `dead`. On older versions, verify with
  `grep '^State' /proc/<pid>/status` (`Z` = zombie), then restart with `WOODS_IGNORE_WATCH=1`
  (or remove `watch_claim.json` and `watch_status.json` under the managed launcher).
- **Host reader reports container daemon dead / `unverified`:** Foreign-host records are unverified
  by default. On Woods `2.2+`, read derived `state` (`dead`, `stale`, `unverified`) alongside
  `recorded_state`; set `WOODS_WATCH_TRUST_FOREIGN_HOST=1` on task/MCP readers when sharing an
  index across host and container (15-minute crash-detection window).

## 3. Missed edits, failed reconciliation & sibling failures

- **Initializer deleted while watch stopped / edits during publication:** Woods `>= 2.0.0` tracks
  deleted boot inputs as full-extraction obligations and uses source-capture boundaries on startup.
  On older builds, stop watch, run one full `woods:extract` on settled source, then restart.
- **Watch fails to recover after deletion-only / empty-touch errors:** Woods `>= 2.1` retains
  pathless deletion retries and surfaces failed flow withdrawal as `degraded`. Inspect generation
  and publication errors rather than assuming an empty touched-unit list means success.
- **Missed edits under shared directory alias:** Woods `>= 2.0.0.beta3` preserves independent
  logical aliases while pruning cycles; on older builds, run manual extraction until upgraded.
- **One extractor fails while a sibling succeeds:** Woods `>= 2.1` refuses the whole publication
  and keeps the previous generation active. Fix the logged failure and retry the full batch.
  (Custom pipeline operator tools are not registered on packaged `woods-mcp`.)

## 4. Identity mismatches, cleaned dirs & session traces

- **Manager, policy, migration, or state-machine identity mismatch:** Woods `>= 2.1` inspects
  historical migration declarations without executing them, distinguishes `self.call` vs `call`
  chunks (rebuild embeddings after upgrade), and recognizes default/parenthesized `state_machine`
  declarations. Run full `woods:extract` after upgrading; never load historical migrations to force
  discovery. See [EXTRACTOR_REFERENCE.md](https://github.com/lost-in-the/woods/blob/v2.2.0/docs/EXTRACTOR_REFERENCE.md).
- **Cleaned index directory still exists:** Woods `>= 2.0.0` retains the output directory and its
  hidden writer lock guard on `woods:clean`; do not remove the guard while writers may run.
- **`session_trace` reports `ambiguous_identity`:** A dependency exists under multiple published
  types. Use `depth: 0` for the timeline or inspect each named candidate with explicit `lookup`
  types; re-extracting will not remove a valid cross-type collision.
