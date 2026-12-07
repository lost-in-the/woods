# Woods Diagnosis: Published Index, Validation, Git & Exports

Contents:
1. [Upgrades, collisions & semantic graph validation](#1-upgrades-collisions--semantic-graph-validation)
2. [Publication failures, writer fencing & retention pins](#2-publication-failures-writer-fencing--retention-pins)
3. [Git enrichment, shallow clones & linked worktrees](#3-git-enrichment-shallow-clones--linked-worktrees)
4. [Runtime removals, profiling & external exports](#4-runtime-removals-profiling--external-exports)

---

## 1. Upgrades, collisions & semantic graph validation

- **Incremental/refresh refuses flat index or writer `< 2`:** Run one full `woods:extract` and
  `woods:validate` per [UPGRADING_TO_2.md](https://github.com/lost-in-the/woods/blob/v2.2.0/docs/UPGRADING_TO_2.md#3-clean-and-re-extract).
  Never relabel `manifest.json` or strip its `woods_version` field.
- **`same-type identifier collision`:** Inspect both named files and verify the Rails loader is
  Zeitwerk `>= 2.6.9` (classic mode or older Zeitwerk collides on wrapper-nested classes). Woods
  `>= 2.1` keeps the prior generation intact on collision and fixes `Struct`/`Data` child naming,
  `autoload_lib_once` naming, and surviving-file ownership moves (submit both moved paths together
  for file-derived identities). Never disable collision checks or rename valid constants to work
  around an older writer.
- **Semantic graph validation errors:** Preserve the failing generation and exact error, run a
  fresh full extraction with the intended bundle, and re-validate. Never hand-edit derived graph
  files; repeated failures on a fresh full run are an extraction bug. See
  [semantic recovery](https://github.com/lost-in-the/woods/blob/v2.2.0/docs/TROUBLESHOOTING.md#semantic-graph-validation-errors).
- **External targets (`http_api`) losing dependents / missing reference cache:** Upgrade to a
  supporting writer (`>= 2.1` / `2.2`) and run one full `woods:extract` to rebuild the reference
  cache; increasing traversal budgets cannot restore unrecorded edges.

## 2. Publication failures, writer fencing & retention pins

- **`Could not publish generation`:** The candidate payload was written but never activated;
  readers keep serving the prior generation. Fix the filesystem/space/permission error and rerun.
- **`no longer held by this writer` (writer fencing, Woods 2.2+):** A paused writer lost its lock
  lease and refused to publish over a successor. Check the active writer and rerun only if this
  run's changes are still absent.
- **Handled source errors on incremental/refresh:** Previous generation stays active and watch
  batches stay pending; fix the logged source error and retry the complete batch.
- **Custom readers & retention pins:** Resolve `generation.json` once and hold the manifest lock
  for a consistent copy; never pick the highest payload directory. Woods `2.2.0` adds persistent
  `woods:pin[N]` / `woods:unpin[N]` (listed by `woods:stats`), protecting payload retention only
  (not snapshots or `woods:clean`). See [INDEX_LAYOUT.md](https://github.com/lost-in-the/woods/blob/v2.2.0/docs/INDEX_LAYOUT.md).

## 3. Git enrichment, shallow clones & linked worktrees

- **Shallow-checkout warning:** Fetch full history (`git fetch --unshallow` or `fetch-depth: 0`),
  then run full `woods:extract` (depth 2 only gives a 2-commit diff).
- **`Git enrichment omitted` / missing per-unit Git metadata:** Check `git --version` inside the
  extraction environment (`>= 2.31` required for streamed history) and repository/object access.
  `GIT_SHA` and structural `ready` do not certify history availability. Re-extract after repairing.
- **Linked-worktree branch/SHA mismatch:** Mount the complete shared `.git` at its original host
  path or set `WOODS_GIT_DIR` to the worktree-specific `.git/worktrees/<id>` directory (derived
  from Git metadata, not branch name). See
  [worktree mounts](https://github.com/lost-in-the/woods/blob/v2.2.0/docs/TROUBLESHOOTING.md#git-directory-mounts-for-linked-worktrees).
- **Incremental CI (`CHANGED_FILES` / base ref):** Restore only an index built from the exact PR
  base commit and fetch sufficient history; cold caches need full `woods:extract`. See
  [incremental CI](https://github.com/lost-in-the/woods/blob/v2.2.0/docs/INCREMENTAL_EXTRACTION.md#github-actions-with-an-exact-baseline).

## 4. Runtime removals, profiling & external exports

- **Stale runtime units after bundle update:** Run a full `woods:extract` in a fresh Rails process
  with the updated bundle, then `woods:validate`. Disabling `precompute_flows` withdraws stored
  flows on the next successful writer run.
- **Slow extraction (`WOODS_PROFILE=1`):** Measure process boot and resident-cycle phases
  separately; current Woods prints disjoint phases plus `[profile total]`.
- **Reopened `lib/` units:** Inspect all `source_contributors` (primary `file_path` is not full
  ownership). Missing dependency-owned components/channels are intentional.
- **Notion / Unblocked / Obsidian export conflicts:**
  - `ambiguous export URI` means two types share an identifier and source file — report the
    collision; never force-delete or rename public identifiers.
  - Obsidian `refusing <path>: unmanaged or modified destination` protects user edits; back up
    and move aside or pick a new vault directory rather than forging `_woods/ownership.json`.
  - Unblocked ref moves require explicit `UNBLOCKED_DRY_RUN=1` and `UNBLOCKED_MIGRATE_FROM_REF`;
    preserve receipts and never force-purge to clear unresolved ownership.
  - See [OBSIDIAN_INTEGRATION.md](https://github.com/lost-in-the/woods/blob/v2.2.0/docs/OBSIDIAN_INTEGRATION.md)
    and [UNBLOCKED_INTEGRATION.md](https://github.com/lost-in-the/woods/blob/v2.2.0/docs/UNBLOCKED_INTEGRATION.md).
