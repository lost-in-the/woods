# Incremental Extraction

`woods:incremental` re-indexes only what changed. This page states the
correctness contract it is held to, the inventory of which path class triggers
which work, how to run the differential harness that enforces the contract, and
what is still out of scope.

Background: [#164](https://github.com/lost-in-the/woods/issues/164).

## The contract

> After any sequence of file create / modify / delete / rename operations, an
> index maintained purely by `extract_changed` is **indistinguishable from a
> cold `extract_all` of the same tree**.

Indistinguishable means: the same unit identifiers, the same per-unit JSON
content, the same `_index.json` per type, the same graph nodes / edges /
reverse edges / file map / type index / stats, PageRank recomputed, the
same manifest counts and `graph_analysis.json` — and, when flow
precomputation is enabled, the same `flows/flow_index.json`, the same
flow documents, and the same flow annotations on controller units.

`dependency_graph.json` is compared byte for byte, PageRank included.
Every tolerated difference is a row of `IndexComparison::MASKS` in `spec/support/index_comparison.rb`; the main ones:

| Tolerated | Why |
|---|---|
| Wall-clock stamps (`extracted_at`, `generated_at`, and the digest over it) | A unit an incremental run correctly left alone keeps an older stamp. |
| Keyed source digests and capture accounting | Each index has its own private key; an incremental run reuses digests. |

The unit-file write skip ignores only Woods' top-level `extracted_at` stamp.
A nested metadata field with the same name is application data: changing it
rewrites the unit in both compact and pretty JSON output. On supporting
Woods 2.1 writers, an already registered unit that re-extracts to the same
result also stays out of the touched set, Git enrichment and dependents updates.
Derived metadata or dependency differences still use normal registration.

"The same result" compares what the extractor produced. The published unit
also carries what the second pass adds after registration: `dependents`, Git
facts, and the edges the source-reference pass resolved. A fresh unit has none
of them yet, so they are left out of the comparison (included in Woods 2.2;
earlier writers compared them, and a unit with one dependent never matched).
Controller flow annotations (`metadata[:flow_paths]`) are left out too when
the run's flow refresh reconciles them: `precompute_flows` is on and the
published payload holds a flow family (included in Woods 2.2, #994; earlier
writers compared them, so every flow-bearing controller in the blast radius
was rewritten with only `extracted_at` different, and counted). A controller
retained this way still goes to the flow refresh, which reassembles or carries
its flows like a re-extracted one (see [Flow artifacts](#flow-artifacts)). The
refresh rewrites the unit, and counts it as touched, only when its annotation
really changes. With the gate off, or no published flow family, the annotation
is compared as before.

The top-level constant verdicts in `flows/top_level_constants.json` (#967) are
derived from the whole graph on every flow refresh. When they differ from the
previous generation's, every controller whose carried flow calls a receiver
whose verdict changed (`Name`, `Name.new` or `Name.action`, unrooted) is
reassembled, so its stored flow matches both a full run and an on-demand
`trace_flow` assembly. The verdicts are read from the booted process, so a
change that defines or removes a top-level constant without touching an
indexed file (a new gem) is picked up only by the next run that refreshes
flows.

The comparison runs before the method table, callback and filter declaration
sites and test examples are recorded, and leaves them out on both sides: they
are derived from the source and metadata it already compares. A unit re-derived
unchanged keeps the tables its published JSON carries, so a gem release that
changes how they are computed refreshes them only with a full extraction, the
same contract as units outside the blast radius.

| Retained unit | What still happens |
|---|---|
| Gains or loses a caller | Its `dependents` are rewritten by the second pass. |
| Its source file is in the change set | Git facts are rechecked; a moved history rewrites the unit and counts it as touched. |
| Targeted refresh (no change set) | Git facts are rechecked for every retained unit. |
| Holds source-reference edges | Edge ownership carries into the next `source_references.json`. |

`graph_analysis.json` used to be a fourth row, tolerating list ordering. It no
longer is: the analyzer is order-independent and the oracle compares the file
exactly. Tolerating the ordering there meant the harness, the only test that
compares a full run against an incremental one, could not see the very
dependence the analyzer's determinism work existed to remove.

Graph targets use string identifiers even when an extractor emits a symbolic
external target such as `:http_api`. Full and incremental runs retain every
reverse dependency across JSON restoration and re-registration, including
contributions from units sharing an identifier under different types. Unit
dependency metadata retains its extractor-provided values. If an older version
already lost reverse dependencies on these targets, run a full extraction once
to restore them; loading the damaged graph cannot recover discarded entries.

The contract assumes the incremental run loads the same extraction-shaping
configuration as the full run it builds on. Included in Woods 2.2: every
published manifest records `extraction_config`, one SHA-256 digest per
`Woods::Configuration::EXTRACTION_KEYS` setting (globs, settings readers,
declared table consumers, test helpers and the like). Incremental extraction
and targeted refresh refuse with `Woods::ExtractionError`, naming the changed
settings but never their values, when a digest differs. Run a full
`woods:extract` after changing one. A baseline published before the fingerprint
existed, or before a setting joined it, logs a warning and runs; its next full
extraction records the digests.

The contract also assumes the run can read the baseline the published generation names.
When `generation.json` names a payload directory that is missing (deleted, an unmounted volume, a partial cleanup),
incremental extraction and targeted refresh refuse with `Woods::ExtractionError` before writing anything.
They also refuse when that directory holds no `dependency_graph.json`,
or when a published generation names no payload and the output root holds no `dependency_graph.json`.
A graph an embedding caller holds in memory does not stand in for a published generation's graph file,
because it may predate that generation; it serves as the baseline only before any generation is published.
Earlier writers started such a run from an empty or stale graph and published the result as a new generation,
without the units and edges the run did not touch.
Run a full `woods:extract` to rebuild the index.

This matters most for **incremental CI chains**: restore the previous graph,
run `woods:incremental` per merge. There, a unit that goes missing propagates
forward run over run instead of being erased by the next full rebuild.

## Which changes the task sees

`woods:incremental` builds its change set from the first of these that applies
(`RakeHelpers#woods_incremental_changed_paths` and `#woods_incremental_range`):

| Source | Diff | Working tree |
|---|---|---|
| `CHANGED_FILES` is set | None. The comma-separated list is the change set. | Not read. |
| `CI_COMMIT_BEFORE_SHA` is set (GitLab) | `git diff <before>..<CI_COMMIT_SHA or HEAD>` | Not read. |
| `GITHUB_BASE_REF` is set (GitHub Actions) | `git diff origin/<ref>...HEAD` (from the merge base) | Not read. |
| None of the above (the default) | `git diff HEAD~1`: one revision, compared with the working tree | **Included.** |

The default is one revision, not a range, so git compares `HEAD~1` with the
files on disk. Its change set is the last commit **plus every uncommitted
change to a tracked file, staged or not** (including `git add -N` paths). A
file changed in the last commit and reverted on disk drops out.

The default also adds every file that **no longer matches the published
index**, whatever git says about it. The published source manifest records a
digest for each captured file, so a file modified since that capture whose
bytes differ is known exactly. This covers an edit that was extracted and
then reverted (it leaves the diff while the index still holds the edit), a
new file git does not track yet, and the deletion of a file that was indexed
while untracked. The task prints how many it added. A CI
range and `CHANGED_FILES` are used as given.

A run meant to cover one
commit therefore also covers local edits. When one of those edits is a
restart input (a local `Gemfile` pin, an initializer), the run is a full
extraction.

To leave the working tree out, commit, stash or revert local changes first,
or set `CHANGED_FILES` (for example
`CHANGED_FILES="$(git diff --name-only HEAD~1 HEAD | paste -sd, -)"`). The CI
ranges never read the working tree.

When a restart input forces a full extraction, the task names each forcing
path and its source after the changed-file list (#948). The first ten are
listed; the rest are counted:

```text
Full extraction forced by 2 restart inputs (state captured at boot, which an incremental run cannot refresh):
  - Gemfile (working tree, uncommitted)
  - Gemfile.lock (committed in HEAD~1..HEAD)
Uncommitted changes are included: with no CHANGED_FILES or CI range, the change set is `git diff HEAD~1` against the working tree (staged and unstaged), plus files that differ from the published index. Commit, stash or revert them, or set CHANGED_FILES, to leave them out.
```

A source reads `committed in <range>`, `working tree, uncommitted`, both
(`committed in HEAD~1..HEAD, then changed again in the working tree`),
`named by CHANGED_FILES`, or `source unknown` when git cannot attribute the
path. Woods works the source out with two extra diffs, `HEAD~1..HEAD` and
`HEAD`, and only once a full run is already decided. The note about
uncommitted changes appears only when a forcing path came from the working
tree.

## Exit behavior in CI chains

The task decides what to do before it extracts, and the exit code is part of
that decision — a green job that silently skipped the sync is exactly the
failure a CI chain cannot afford:

| Situation | Behavior |
|---|---|
| `CHANGED_FILES` is set | Comma-separated application-relative or contained absolute paths; normalized before filtering. Git is not consulted. |
| The git range resolves | Current behavior: extract the changed paths, or exit 0 with `No relevant files changed` when nothing relevant changed. |
| A changed input requires a restart | On revisions containing #588, the fresh one-shot task selects full extraction before relevance filtering, including schema-only changes. It prints each forcing path and whether it came from a commit or the working tree ([above](#which-changes-the-task-sees)). |
| The range fails **and** a `:running` watch daemon maintains the index | Stand down with a printed reason, exit 0 — the daemon's start-up catch-up covers whatever changed. |
| The range fails otherwise | Actionable error naming the range, **exit 1**. |
| There is no `git` binary at all | Same two rows as above: the failure reads `git unavailable: …` and takes the daemon-coverage decision, rather than dying with an `Errno::ENOENT` backtrace. |

Changed paths are normalized lexically before the task's relevance filter:
trailing root slashes, duplicate separators and `.`/`..` segments do not create
separate changes or bypass matching. Paths outside `Rails.root` are excluded.
Missing files remain representable; symlinks are not resolved. The task-boundary
normalization and nested-application Git paths are included in Woods 2.1;
check the installed revision before relying on them.

**Included in Woods 2.1:** incremental extraction and targeted refresh refuse
legacy flat artifacts with a manifest and generations whose manifest records a
writer major version below 2. Run a full `woods:extract` before resuming partial
updates. Missing writer provenance in a generation remains compatible with early
v2 betas. Reading old indexes and rebuilding them fully remain supported; see
[the v1 upgrade procedure](UPGRADING_TO_2.md).

The range comes from `CI_COMMIT_BEFORE_SHA..CI_COMMIT_SHA` (GitLab),
`origin/$GITHUB_BASE_REF...HEAD` (GitHub Actions), or `HEAD~1` (default; it
also reads the working tree, see [above](#which-changes-the-task-sees)).
Whitespace-only CI variables are ignored; a nonempty GitLab before-SHA with
no current SHA compares against `HEAD`. Nonempty invalid revisions still fail.
An unresolvable range — a GitLab zero-SHA on a new branch, an unfetched base ref,
a shallow clone with no `HEAD~1` — cannot establish which files changed.
The task must not mistake that failed diff for an empty change set.
A degraded daemon covers nothing, so it
does not stand the run down. `WOODS_IGNORE_WATCH=1` removes daemon coverage
too — with it set, a failed range exits 1. A slim image with no `git` binary
resolves to the same decision rather than a raw `Errno::ENOENT`: the failure is
reported as `git unavailable: …`, so a daemon-covered tree still stands down
and an uncovered one still gets the remediation text.

Recovery choices, in the order they are worth trying:

1. Repair or provide the range: fetch the actual base ref and enough history
   to find its merge base, or correct the CI environment variables that build
   it. Depth two alone does not fetch a pull request's base branch.
2. Set `CHANGED_FILES` explicitly from your CI platform, bypassing git range
   resolution entirely.
3. Run a full `woods:extract` when the range cannot be repaired this run.

The diff itself is rooted at the extracted application (`git -C Rails.root`),
independently of the process working directory. Paths are application-relative
even when Rails lives below the repository root. Deletions and both sides of
renames within the application remain in the change set; sibling applications
are excluded. An explicit `WOODS_GIT_DIR`
selects that Git directory's HEAD for both the diff and manifest provenance.
For a linked worktree, use its worktree-specific directory within the complete
shared layout; selecting the shared root instead reads the primary checkout's
HEAD. See [worktree mount verification](TROUBLESHOOTING.md#git-directory-mounts-for-linked-worktrees).
Git-only changes may not trigger the source-file watcher; see the
[watcher limitation](WATCH_DAEMON.md#watcher-backends).

Named, source-defined app modules included by runtime models are tracked as concern units even
outside `concerns/` directories. Changing their source refreshes their includers,
including inlined code and callback analysis. Multiple runtime mixins sharing a source
file retain separate identities and refresh all their includers. Run a full extraction after upgrading
to populate these previously missing source mappings.

A loaded module that extends `ActiveSupport::Concern` is a concern unit wherever it
lives (#996). Adding or removing that `extend` moves the unit between `concern` and
`poro` (or `lib`) in an incremental run as in a full one: the changed file routes to the
concern runtime entry point and to its path owner, and module reconciliation removes
the unit from the family that no longer owns it. A module that is never loaded keeps
its current type.

### GitHub Actions with an exact baseline

The restored index must describe the first commit in the selected diff.
A cache from an unrelated branch or older commit is not a valid baseline for
`HEAD~1` or a pull request's merge base. The recipe below restores only the
selected commit's exact cache key and runs full extraction on a cache miss.
It fetches complete history and the actual pull-request base ref; see
[checkout's history setting](https://github.com/actions/checkout#usage) and
[cache restore's exact-hit output](https://github.com/actions/cache/blob/v4/restore/README.md#outputs).

Adapt database setup, Ruby configuration, and the index path to the host app.
This example runs from a Rails app at the repository root. For a nested app,
set the run steps' working directory and adjust the cache path, hash paths,
and cache namespace to identify that app. Include every extraction-affecting
configuration input in the cache namespace; change it after a Woods upgrade
that needs a full baseline. An unverified or incomplete prior index needs a
full extraction even when a cache key matches.

```yaml
# .github/workflows/woods.yml
name: Update Codebase Index
on:
  push:
    branches: [main]
  pull_request:

jobs:
  index:
    runs-on: ubuntu-latest
    env:
      RAILS_ENV: test
      WOODS_IGNORE_WATCH: "1"
    steps:
      - uses: actions/checkout@v4
        with:
          fetch-depth: 0
      - uses: ruby/setup-ruby@v1
        with:
          bundler-cache: true
      - name: Select the baseline commit
        id: base
        env:
          WOODS_BASE_REF: ${{ github.base_ref }}
          WOODS_BEFORE_SHA: ${{ github.event.before }}
        run: |
          if [ -n "$WOODS_BASE_REF" ]; then
            git fetch --no-tags origin "+refs/heads/$WOODS_BASE_REF:refs/remotes/origin/$WOODS_BASE_REF"
            base="$(git merge-base "origin/$WOODS_BASE_REF" HEAD)"
          elif [ -n "$WOODS_BEFORE_SHA" ] && git rev-parse --verify "$WOODS_BEFORE_SHA^{commit}" >/dev/null 2>&1; then
            base="$WOODS_BEFORE_SHA"
          else
            base=""
          fi
          printf 'sha=%s\n' "$base" >> "$GITHUB_OUTPUT"
      - name: Restore exactly that baseline
        id: index-cache
        if: steps.base.outputs.sha != ''
        uses: actions/cache/restore@v4
        with:
          path: tmp/woods
          key: woods-v2-app-${{ runner.os }}-${{ hashFiles('Gemfile.lock', 'config/initializers/woods.rb') }}-${{ steps.base.outputs.sha }}
      - name: Prepare the application database
        run: bin/rails db:prepare
      - name: Update the index
        env:
          WOODS_EXACT_BASELINE: ${{ steps.index-cache.outputs.cache-hit }}
          CI_COMMIT_BEFORE_SHA: ${{ steps.base.outputs.sha }}
          CI_COMMIT_SHA: ${{ github.sha }}
        run: |
          if [ "$WOODS_EXACT_BASELINE" = true ]; then
            bin/rails woods:incremental
          else
            bin/rails woods:extract
          fi
      - name: Validate the index
        run: bin/rails woods:validate
      - name: Save the validated current index
        uses: actions/cache/save@v4
        with:
          path: tmp/woods
          key: woods-v2-app-${{ runner.os }}-${{ hashFiles('Gemfile.lock', 'config/initializers/woods.rb') }}-${{ github.sha }}
```

There are deliberately no `restore-keys`: a partial match selects full
extraction. A first push, an unavailable before-SHA, or an absent baseline
cache also selects full extraction. A failed explicit PR-base fetch stops the
job with its Git error. The validated publication is saved under the current
checkout's SHA, never under the old baseline key.

For Docker CI, run database preparation and Woods tasks through the application
service, forward the selected CI variables into that container, and cache the
host-visible mount of the same index. Fetching the base only on a host whose
Git object store is absent from the container does not make that range usable
inside the application.

## Handled source errors and retry

Included in Woods `2.0.0`: when an incremental extraction or named refresh
records a handled consumer error (for example malformed locale or schedule
YAML), it raises `Woods::ExtractionError` before publishing. Empty output from
that failed consumer does not authorize replacing or deleting its last-good
units. The published generation and source provenance remain unchanged,
including when other files in the batch extracted successfully.

Fix the source error named in the extraction log, then retry the **complete
batch**, or the same named refresh. The watch daemon reports degraded and keeps
the failed batch pending for retry. An error on one file does not mark a later
successful file as failed, but the batch still cannot publish until all handled
errors are resolved. This does not change full extraction's existing tolerance
for handled consumer errors; its source-freshness report marks those scopes
unverified.

## What a run does, in order

`Extractor#extract_changed` is order-sensitive; each step exists because of the
step before it.

1. **Blast radius** from the *pre-change* graph, so dependents of a file that
   just disappeared still get re-extracted. Unbounded by default; see
   [Bounding the blast radius](#bounding-the-blast-radius).
2. **Reconcile changed paths.** Every changed path that still exists is handed
   to the file-based extractors that claim it (`PathDispatcher`), and units the
   path no longer produces are dropped. This is what indexes a file the index
   has never seen, and what removes definitions deleted from a surviving
   source file. Multi-file Rake tasks use wholesale reconciliation below.

   **Included in Woods 2.1:** changed-path candidates are collected and checked
   before registration or pruning. Moving an identity out of a surviving file
   works in either changed-path order only when completed extraction proves
   the old file no longer produces it and the new owner is unique. Failed or
   unsupported extraction cannot release an owner. For runtime classes, a
   complete eager load, an authoritative discovery inventory with one current
   class, and that class's canonical source location can establish the move.
   Jobs and serializers additionally require their complete file/runtime
   inventory to rule out a source-only duplicate. GraphQL's mixed runtime/file
   inventory does not grant this authority.
   Incomplete eager loading cannot establish a surviving-file ownership move;
   genuine simultaneous source owners still abort before publication.
3. **Re-extract the rest of the blast radius**: units whose own file did not
   change but which depend on something that did.

   A reference resolves by name against the loaded constants, so an edit in another file can move it.
   Adding `Billing::ReconcileJob` retargets an unchanged `Billing::Invoice` that enqueues `ReconcileJob`.
   No graph edge leads there, so such units join the blast radius by name.
   `RenderScope` reads the constants each changed Ruby file adds, removes or redefines, as in step 4.
   Every unit whose source holds a reference through one of those names is re-extracted.
   The preceding generation's source-reference cache lists the references, so no source is parsed again.
   A method body edit touches no constant and adds no unit.
   An edit the syntax tree cannot read counts every constant the file declares.
   A constant created only by name at run time (`const_set`) is not followed.
4. **Reconcile class-based types** against each extractor's
   `#discoverable_classes`, classes added since the last extraction, and
   classes the graph still holds that the set no longer contains. Exact by
   construction: it is the same discovery code a full extraction uses, so
   there is no path-to-constant guessing.

   **Included in Woods 2.1:** jobs and serializers reconcile their combined
   file/runtime inventory whenever a Ruby source path changes. Resolved metadata
   can depend on another file without a recorded graph edge, such as a nested,
   class-discovered job's `queue_as Settings::QUEUE`. Runtime queue enrichment
   applies only to class-discovered jobs; file-discovered jobs keep source-based
   queue metadata. Non-Ruby batches refresh only hybrid families
   already reached by the pre-change dependency graph. The application must have
   loaded the changed runtime before extraction, through a fresh boot or reload.

   Components and view components re-run with them on a Ruby edit only when
   the edit touched a constant they resolve. `RenderScope` reads the
   constants a file defines from its syntax tree before and after the edit
   (the file before is recovered from the published units that hold it), and
   compares the touched names with the names the families resolved (render and
   slot targets, unresolved and external names) and the ancestors of their
   classes. A method body edit, or a new class nothing renders, re-runs
   neither family. An edit it cannot read re-runs them: a path outside an
   `app/` directory, a syntax error, `const_set`, `autoload`, or a method named
   like a constant (a Kit method). A part of a file that no published unit
   holds is read as new, which can only make an edit look larger. A render
   edge names the component the running app would reach, resolved against the
   loaded constant tables (lexical scope, included Phlex Kits, top level), so
   creating `Billing::V2::TierGrid` retargets an unchanged
   `Billing::V2::ManagePage` that already renders `TierGrid.new`, and no graph
   edge leads there. Controllers resolve their render edges the same way:
   a Ruby edit that touches a constant a controller resolves refreshes that
   controller, including a component or alias defined in a service file or
   another directory outside `component_paths`. Selection also checks render
   constants as written, since an alias can name a different component class.
   Ancestor matching uses qualified
   names, so `Importers::Base` does not match `ActionController::Base`. Readable
   `lib/` edits use their published previous source to narrow selection too.
   An unrelated readable edit leaves other controllers untouched; an opaque
   edit or a `lib/` edit without a recorded baseline conservatively refreshes
   every controller.
   A controller holding an unresolved render still re-runs on any Ruby edit,
   so a component created elsewhere can resolve it. Only units whose output
   changed are rewritten. The same
   reload requirement applies: a constant the process has not loaded, or has not
   unloaded, resolves as that process sees it. View components also re-run when
   a sidecar template changes (a template with a Ruby file of the same name
   beside it, or named for the directory it is in), because their render edges
   are read from those templates and the graph records only the Ruby file.

5. **Re-run whole-app extractors** whose trigger paths changed, replacing that
   unit type wholesale.
6. **Prune vanished units**, so anything steps 2–5 resurrected against a
   deleted file is swept in the same run rather than surviving as a ghost.
7. **Reconcile class-based types once more**, because pruning can un-know a
   class the first pass skipped: a class-based file moved between autoload
   directories with its constant unchanged still looks known when step 4 runs,
   so it is not re-extracted, and step 6 then removes it for its vanished old
   path. This pass re-adds it in the same run instead of waiting for some later
   run to notice. It skips everything else step 6 pruned (`except:`), because
   without a reload a constant outlives the file that defined it, otherwise
   deleting `app/models/user.rb` would prune `User` only for this pass to find
   it still in `ActiveRecord::Base.descendants` and re-register it against a
   path nothing can ever remove again. What separates the two shapes is
   loader-derived constant identity, not a textual class-name match: a pruned
   identifier is re-added only when the active Zeitwerk loader governs a
   changed file for exactly that constant (`cpath_expected_at` — the loader's
   inflector, ignores, and root namespaces decide — and the file declares it).
   A loader non-claim is authoritative: an unmanaged or declined path re-adds
   nothing. So a moved file whose governed constant matches qualifies, while
   another namespace's same-demodulized file, a mention in a comment or
   string literal, and an unrelated addition in the same batch do not.
   Idempotent when nothing was pruned.

8. **Reconcile source references** on Woods 2.1 writers described in
   [constant source references](EXTRACTOR_REFERENCE.md#constant-source-references).
   Resolve cached candidates against the complete current typed unit registry,
   update callers' forward relationships, and refresh targets' reverse
   relationships. Unresolved candidates allow an unchanged caller to gain an edge
   when its target becomes indexed. Parsing is reused only when the captured
   source identity still matches.

9. **Reconcile documentation references.** Every published `doc` unit's
   mentions and links are resolved again against the complete typed unit
   registry, the same resolver a full extraction uses. A document whose edges
   or `resolved` flags changed is rewritten and its targets' reverse
   relationships refreshed; one that did not is left untouched, so a run that
   changes nothing a document names publishes nothing. Like step 8, the
   rewrite is not an extraction and keeps the unit's timestamp and Git facts.
   See [DocExtractor](EXTRACTOR_REFERENCE.md#docextractor).

Documentation units are outside the blast radius: a code change never
re-extracts the documents that mention it, because a document's own content
does not depend on that code. Step 9 is what keeps their edges current.

Git enrichment uses the same eligibility checks in full and incremental runs:
existing app-owned files under `Rails.root`, excluding `vendor/`, `node_modules/`,
and framework/gem source units. Each typed unit resolves its own file history,
even when its identifier is shared by another type.

Then the second pass: `dependents` and `metadata.git` are refreshed on every
touched unit (the incremental equivalents of full extraction's phases 2 and 4),
type indexes are regenerated, the graph, `graph_analysis.json` and the
manifest are written, and — with flow precomputation enabled — the run's
controller delta gets the same flow treatment a full run gives (see
[Flow artifacts](#flow-artifacts)).

A run that changed nothing **does not rewrite the manifest**. The manifest
timestamp drives `woods_status.staleness_seconds`, and touching it after a no-op
would report the index as freshly synced when nothing was re-read.

## Bounding the blast radius

`incremental_blast_radius_depth` bounds how far step 1 walks from the changed
files' own units. It takes three kinds of value:

| Value | Walk | Use |
|---|---|---|
| `:structural` (default, #946) | Inheritance, include and extend edges to any depth; every other edge one hop, from the changed units and from every unit that structural walk reached | Most trees |
| `nil` | The unbounded transitive closure: every unit that reaches the changed file, at any depth | The equivalence guarantee without relying on edge kinds; the default before #946 |
| A positive Integer | That many reverse hops of any kind | Only a tree with no STI grandchildren |

The reason to bound it is cost. A unit's extracted content is mostly a
function of its own source and its own reflection, so on most graphs the deep
half of the closure re-derives bytes that do not change. On one production app
of about 11,400 units, a one-line non-leaf edit re-derived 7,243 units
unbounded (88% of a full extract's time) and 440 under `:structural`, about
half the time, with the same payloads as a full extract. On a 200-service chain
in the dummy app, one leaf edit re-extracts 200 units unbounded and 2 at a
depth of 1.

What a bound must still reach is what a unit inherits. An STI grandchild reads
its grandparent's reflection: `SportsCar < Car < Vehicle` inherits `Vehicle`'s
associations, validations and callback chain. The graph records the one-hop
superclass edge each class carries, so the grandchild sits two inheritance
hops out while its content depends on hop zero. `:structural` follows those
edges to any depth; a depth of 1 does not, and on the field app it missed 17
STI descendants that a full run re-derived. The equivalence spec holds both
`:structural` and a depth of 1 to a full run, including that case for
`:structural`.

A nested `has_many :through` is reached in one hop: the model publishes a
`through_chain` edge to every model its through reflection's chain passes
through, so `Owner has_many :parts, through: :bridges`, where Bridge's `:parts`
runs through Link, depends on Link directly, and the equivalence spec holds
that to a full run under `:structural` (#963). Flows keep their own radius:
with `precompute_flows` on, every previously published controller within the
flow assembler's depth of the change is reassembled from its previous payload,
whether or not a bounded walk re-extracted it, so a bound narrows unit
re-extraction and never flow reassembly.

What `:structural` cannot do is follow an inheritance edge the graph lacks,
and an included module that every controller shares still reaches every
controller. Set `nil` on a tree where either matters.

What the bound never affects is `dependents`. Edges change only when a unit is
re-extracted, and the run marks every target of a re-extracted unit's edges,
before and after registration, so a unit that gains or loses an inbound edge
is rewritten by the second pass whether or not the walk reached it.

## Dispatch inventory

### Per-file

Routed by `PathDispatcher.file_rules`. Rules reference each extractor's own
`*_DIRECTORIES` constant, so adding a directory there flows through
automatically.

| Path class | Extractor |
|---|---|
| `app/services`, `app/interactors`, `app/operations`, `app/commands`, `app/use_cases` | services |
| `app/jobs`, `app/workers`, `app/sidekiq` | jobs |
| `app/serializers`, `app/blueprinters`, `app/decorators` | serializers |
| `app/decorators`, `app/presenters`, `app/form_objects` | decorators |
| `app/managers` / `app/policies` / `app/validators` | managers / policies + pundit_policies / validators |
| `app/**/concerns/**/*.rb` | concerns |
| `app/models/**/*.rb` (outside `concerns/`) | poros, caching; concerns when runtime model inclusion or `extend ActiveSupport::Concern` confirms a concern |
| `app/**/*.rb`, `lib/**/*.rb` (outside `concerns/`) | runtime model mixins and loaded `ActiveSupport::Concern` modules also dispatch to concerns |
| `app/controllers/**/*.rb` | caching |
| `app/views/**/*.erb` | view_templates, caching |
| `app/views/**/*.haml`, `app/views/**/*.jbuilder` | view_templates, caching |
| `config/locales/**/*.yml` | i18n |
| `config/initializers`, `config/environments`, `config/deploy`, `db/seeds`, and `Gemfile`, `Rakefile`, `config/boot.rb`, `config/environment.rb`, `config/importmap.rb`, `config/deploy.rb`, `db/seeds.rb` | configurations |
| YAML under `config.config_file_paths` (default `config/**/*.yml`, `app/data/**/*.yml`; never `config/locales` or a secret-bearing file) | config_files |
| `db/migrate/*.rb`, `db/?*_migrate/*.rb` (top level only) | migrations |
| `lib/**/*.rb` (outside `tasks/` and generator templates) | libs |
| `spec/**/*_spec.rb`, `test/**/*_test.rb` | test_mappings (that file's unit; see the wholesale triggers below) |
| `config.documentation_paths` (default `README.md`, `docs/**/*.md`, `doc/**/*.md`, `CLAUDE.md`, `AGENTS.md`, `.claude/rules/**/*.md`, `.claude/skills/**/*.md`, `.github/**/*.md`) | docs |

A path can match several rules, `app/policies` is claimed by both
`PolicyExtractor` and `PunditExtractor`, `app/decorators` by both the
serializer and decorator extractors, and all matching rules run.

### Wholesale re-runs

`PathDispatcher.whole_app_rules` → `Extractor::WHOLE_APP_EXTRACTORS`. These
extractors need a complete runtime or directory view, even when a low-level
per-file reader exists. In an already-booted process re-running them is
cheap, which is what makes wholesale replacement the right shape.

| Trigger | Re-runs |
|---|---|
| `config.rake_task_paths` (default `lib/tasks/**/*.rake`, `rake/**/*.rake`, `Rakefile`) and `*.rb` under those directories | rake_tasks (all definitions of every task, and their support files), test_mappings |
| `config/routes.rb`, `config/routes/**` | routes (route units and the `route_file` unit of each draw file), engines, **and** controllers, mailers, components, view components, view templates, test mappings |
| `Gemfile.lock` | engines, middleware, rails_source (gated by `include_framework_sources`) |
| `config/application.rb`, `config/initializers/**`, `config/environments/**` | middleware; `.rb` files also re-run scheduled_jobs |
| `config/recurring.yml`, `config/sidekiq_cron.yml`, `config/schedule.rb`, `config/schedule.yml`, `config/sidekiq.yml` | scheduled_jobs |
| `app/jobs/**/*.rb`, `app/workers/**/*.rb`, `app/sidekiq/**/*.rb` | scheduled_jobs (a schedule entry's `job_class_resolved` follows whether its class is loaded) |
| `app/models/**/*.rb` | state_machines |
| `db/schema.rb`, `db/structure.sql`, `db/migrate/**/*.rb`, `db/?*_migrate/**/*.rb` | state_machines |
| `<root>/**/*.rb` for each `event_paths` root (default `app`) | events |
| `spec/factories/**`, `test/factories/**` | factories, test_support |
| files under `config.test_support_paths` (default `spec/support/**`, `spec/*_helper.rb`, `spec/lib/**`, and the same under `test/`; never the test files `test_mappings` claims) | test_support, test_mappings |
| `db/views/**/*.sql` | database_views |
| `config.graphql_document_paths` (default `app/javascript/**/*.{graphql,gql}`, `app/frontend/**/*.{graphql,gql}`; never a path under `node_modules/`, root-level included), `app/graphql/**/*.rb` | graphql_operations |
| `db/schema.rb`, `db/structure.sql`, `db/*_schema.rb`, `db/*_structure.sql`, `db/migrate/**/*.rb`, `db/?*_migrate/**/*.rb`, `app/models/**/*.rb` at the root or under a pack or engine (`**/app/models/**/*.rb`) | database_tables, **and** migrations, database_views, external_consumers (a schema dump or migration); for a model file, only when the live table catalog no longer matches the published table units |
| the file named by `external_table_consumers_path` | external_consumers |
| `app/views/**` templates, `app/controllers/**/*.rb`, `app/mailers/**/*.rb` | view_templates |
| any `config.javascript_paths` module (default `app/javascript/**/*.{js,ts,jsx,tsx,mjs}`, `app/assets/javascripts/**/*.js`) | js_modules; **and** components, view components, view templates when the name map moved |
| any `package.yml`, `packwerk.yml` | packages |
| `app/helpers/**/*.rb`, the file of any module mixed in with `helper`, and (view-side consumers only) any file in `ApplicationController`'s ancestry | view_templates, components, view_components, controllers, mailers: the `helper_call` / `helper_method` consumers. Decided by `HelperCatalog.consumer_keys_for`, not a dispatcher rule. |

Nine of these deserve a note:

- **Rake tasks merge definitions across files.** Any changed or deleted `.rake`
  file reruns the task extractor over all task files. Removing the primary
  definition preserves surviving definitions; removing a secondary definition
  drops its source and dependencies from the shared unit. After upgrading from
  the old per-file rules, run a full extraction to establish a source-freshness
  baseline with the new rule fingerprint.

- **Routes cascade.** `ROUTE_CONSUMER_EXTRACTORS` embed the route table, controllers write each action's routes into unit metadata and into the action
  chunks, and everything using `RouteHelperResolver` resolves navigation edges
  against it. The graph cannot express this, because a route unit depends *on*
  its controller, not the other way round, so walking dependents from
  `config/routes.rb` never reaches them.
- **GraphQL operation documents are wholesale, not per file.** A unit's edges
  come from resolving its selections against the booted schema, and a spread can
  name a fragment in another document. So a document change and a server-side
  change under `app/graphql` both re-run the whole family. The document trigger
  is a named matcher over `config.graphql_document_paths`, read at call time.
- **Test mappings resolve names that live in other files.** A spec's
  `it_behaves_like 'an accessible page'`, `include_context`, custom matcher
  call, `include HelperModule`, or `describe 'ledger'` over a rake namespace
  points at a unit some *other* file defines, and a helper's `included_for`
  reads every support file. Two designs keep that equivalent to a full run: a
  post-pass that re-resolves cached references against the unit registry, or a
  wholesale re-run whenever a lookup input changes. Woods takes the wholesale
  re-run. `TestMappingExtractor` reads the names from source itself (through
  `TestSupportCatalog` and the rake files), never from another extractor's
  published units, so the only thing to get right is the trigger set: a test
  support file, a `.rake` file, or the route table. A changed test file alone
  still dispatches per file, which is what keeps a watch cycle on one spec
  edit to one unit. The cost is a re-read of every test file when support
  changes; unit files whose bytes do not change are not rewritten.
- **JavaScript modules cascade conditionally.** A module's `registered_names`
  come from whichever file registers it, so every module change re-runs
  `js_modules` wholesale. Components and templates reference modules by name
  (`x-data`, `data-controller`, custom element tags), and the graph cannot
  reach them from the module: the edge points the other way. Before any unit
  is rewritten the run reads the name-to-module map the published `js_module`
  units carry; after the re-run it compares that map with the fresh one and
  re-runs `JS_NAME_CONSUMER_EXTRACTORS` only when a name appeared, vanished or
  moved. A body edit inside a module re-runs no consumer. The oracle holds
  both branches to full-extraction equivalence.
- **Database views are wholesale, not per file.** Scenic keeps only the highest
  `_vNN` of each view, so pointing the per-file method at
  `db/views/foo_v01.sql` would index a version a full extraction drops.
- **Tables cascade, and follow the database, not the files.** Table units are
  read from the live schema and from which models claim each table.
  `TABLE_CONSUMER_EXTRACTORS` (migrations, database views, external consumers)
  resolve table names through the same catalog, so they re-run with the
  tables: a model added for a table gives that table's unchanged migration a
  model edge. A model edit re-runs them only when the live catalog differs from
  the published table units (a table, or an owner of one, moved); declared
  consumers read table identifiers only, so an ownership move alone leaves them
  out. The trigger paths are a proxy. **A schema change applied
  with no file change is not seen; run a full extraction.** Schema dumps are
  restart inputs, so `woods:incremental` already selects a full extraction for
  them, and the direct `extract_changed` API refuses them. Models are not
  re-run wholesale with the tables: after the tables re-run, only a model
  whose `table` edge disagrees with the live schema (its table was created,
  dropped, or moved to a qualified identifier) is re-extracted
  (`Extractor#reconcile_model_table_edges`), which also refreshes its columns
  and schema header.
- **Helper edges are a catalog, not a post-pass.** A `helper_call` edge
  depends on which module defines the called name, a fact spread across every
  helper file. The alternative to re-running the consumers, a resolve-later
  pass like source references, needs a candidate cache artifact and its own
  baseline rules. Wholesale re-runs need none: a helper file change re-runs the
  five consumers, an `ApplicationController` ancestry change re-runs the three
  with no owning controller (owned views already follow their controller
  through the blast radius), and a template or component edit rebuilds its
  own edges from a fresh catalog. Helper files change rarely compared with
  templates, so the cost lands on the rare side. A controller re-run also drops
  the flow scope, as a routes re-run does, so every controller's flow document
  is reassembled against its new edges.
- **View templates re-run on any template, controller, or mailer change.** A
  relative partial resolves through the controllers that reach its template
  (see [ViewTemplateExtractor](EXTRACTOR_REFERENCE.md#viewtemplateextractor)),
  so adding a page, a partial, or a controller can move a render edge of a
  template nobody edited, and no graph edge leads from the change to it. The
  per-file rule still runs first; only units whose output changed are rewritten.
- **Packages don't yet claim their members.** `PackageExtractor` (#280) only
  produces `package` units from `package.yml`; it does not annotate which
  package every other unit belongs to. A pack-resident file-based unit is not
  discovered by `PathDispatcher` through its package boundary today
  (follow-up B-175).

### Class-based types

Models, controllers, mailers, components, view components and channels are
**not** dispatched by path. They are reconciled against
`#discoverable_classes` on their own extractor, in **both** directions:
additions are that set minus the graph, removals are the graph minus that set.

For all six, `extract_all` is literally `discoverable_classes.map { … }.compact`,
so absence from the set is exactly "a full extraction would not produce this", the equivalence the incremental path is held to.

Removal is gated on the eager load having **completed**, and that gate carries
the whole safety argument:

- **A partial eager load.** The documented `NameError` fallback loads only
  `EXTRACTION_DIRECTORIES`, so descendants are known-incomplete and the
  difference would be most of the app. Deleting by the type is far worse than a
  stale unit, so a partial load removes nothing.
- **A constant outliving its file.** A resident daemon that has not reloaded
  still holds a deleted class as a descendant, so it is *in* the set and not
  stale, correct for that process. The subsequent reload is what makes it
  removable.

Without this, a class deleted from a file that still exists was never removed
at all: path-keyed deletion sees no missing path, and a class-based unit
records a *convention* path from its constant name, so a second model in one
`.rb` was never attributed to the file it actually lived in. The unit outlived
every subsequent incremental run.

The booted harness cannot cover that case. Zeitwerk unloads only the constant a
file is *expected* to define, so a class defined there as a side effect survives
the reload, stays in `descendants`, and the in-process full extraction the
oracle compares against emits it too, both sides agree, wrongly. The coverage
is in `spec/extractor_spec.rb`, driving the reconciler with a shrinking
discovery set.

### Runtime removals and bundle updates

Hybrid runtime reconciliation (#588) is included in Woods 2.1; check the
loaded writer revision. Jobs and serializers use the union of their directory
scan and current runtime descendants. A Ruby-file change, or a blast radius
containing a job or serializer, reruns both families wholesale. This costs a
complete job and serializer scan for that batch, preserving the same file-pass
precedence, nested identities, JSON and graph facts as full extraction. A
serializer nested in a controller retains its own identity; the controller does
not become a serializer unit. Runtime objects left behind by a reload cannot
claim a name now owned by another constant.

Generated job classes (included in Woods 2.2; see the
[JobExtractor reference](EXTRACTOR_REFERENCE.md#jobextractor)) follow the same
path. Adding or removing the line that calls the generator is a Ruby change, so
the job family is re-run against the reloaded runtime: a new constant gains a
unit, and a constant the reload removed loses it.

All members of those two families are re-extracted, even when only one file
changed. Included in Woods 2.2: a member that re-extracts to the same result is
retained, so it is neither rewritten nor counted as touched. A Ruby change that
alters no unit (a byte-identical rewrite, or a file no extractor claims) ends
as a no-op and publishes no generation. A comment or whitespace edit inside an
indexed file is not such a change: the unit's `source_code` holds the file.

Discovery-based removal requires a complete eager load. Failed or reported-partial discovery
refuses publication, preserving the previous generation; incomplete eager
loading retains missing units. An empty change set does not discover arbitrary
runtime-only additions or removals. Use `refresh(:jobs, :serializers)` after
updating the runtime explicitly, or full extraction in a fresh process after a
bundle change. An old constant still bound in that process remains observable.

After adding, removing, or updating bundled gems, boot the updated bundle in a
fresh process and run:

```bash
bundle exec rake woods:extract woods:validate
```

A `Gemfile.lock` change refreshes engines, middleware, and optional framework
sources. It does not refresh every gem-owned model, job, or other runtime unit.
Their recorded paths or metadata can remain stale, including absolute paths to
a removed gem version and paths under `vendor/`. A full extraction rebuilds
those units against the installed bundle (B-166).

An absent external source path can also mean the validator runs on a different
host or mount from extraction. Confirm the bundle and filesystem context before
rebuilding; a full run in one container does not make its gem paths visible on
another host. Validation warnings identify missing paths, but do not prove a
retained unit matches the currently installed gem when its path still exists.

### Deletion

- Paths named in the change set that no longer exist are **authoritative** for
  any unit type. This covers deleted models and the old side of a rename.
- A **sweep** over registered paths catches callers whose change set is
  incomplete (a git diff that omits deletions, a missed unlink, a branch
  switch). Being a heuristic, it is bounded twice:
  - **To paths a file rule claims.** Some units name a *nominal* path rather
    than a source file, `BehavioralProfile` names `config/application.rb`,
    which no rule claims.
  - **Away from class-based units entirely.** A class-based unit records a
    convention path when its source location can't be resolved, and that path
    need not exist. On Rails < 7.1, `ActiveRecord::SchemaMigration` and
    `ActiveRecord::InternalMetadata` are real `ActiveRecord::Base` descendants
    whose convention path (`app/models/active_record/schema_migration.rb`) no
    application has, and *is* claimed by the PORO rule, so the first bound
    doesn't cover it.

  Sweeping either would delete units a full extraction still produces.
- Only paths under `Rails.root` are considered either way: framework units point
  at gem paths, and an index restored from a CI artifact can carry paths
  produced under a different root.

## Flow artifacts

Everything in this section is gated on `precompute_flows` (default false).
The family has three parts: `flows/flow_index.json` (entry point → relative
document path), one document per controller action, and
`metadata[:flow_paths]` on the controller units.

On revisions containing #588 (included in Woods 2.1), switching the gate off
withdraws the seeded `flows/` family and removes controller flow annotations on
the next full, incremental or targeted-refresh publication. An incremental run
with no changed files still publishes this withdrawal. The preceding generation
is unchanged; any withdrawal failure prevents publication. `trace_flow` then
uses its normal query-time assembly instead of an obsolete precomputed document.

A full extraction computes all three in one pass. An incremental run computes
them for its **delta**:

- **Re-extracted controllers**, and controllers the unchanged check retained
  without comparing their annotation, get their `metadata[:flow_paths]` back, their
  flow documents are re-assembled from the units on disk, and their entries
  replace whatever the previous index held for them — so an action removed
  from a re-extracted controller leaves the index even though the file still
  exists.
- **Controllers the run pruned** (deleted or renamed) leave the index
  entirely.
- **Untouched controllers' entries carry forward** from the previous
  generation, which payload seeding hardlinks into the run's payload
  directory.
  Run one full `woods:extract` after upgrading Woods across changes to flow operations or step expansion.
  Examples include `with_lock` preservation and per-method port expansion.
  By default, `trace_flow` prefers precomputed files on disk.
  Without a full extraction, untouched controllers can keep serving pre-upgrade flow documents.

Re-assembly is scoped further, because a flow document only reaches
`FlowPrecomputer::DEFAULT_MAX_DEPTH` units. The run walks the pre-change graph
to that same depth from its changed files; a re-extracted controller inside
that radius is re-assembled, and one outside it takes its
`metadata[:flow_paths]` back from the previous index without paying for the
assembly. Three cases opt out and re-assemble every re-extracted controller: a
targeted `Extractor#refresh`, which has no change set; a routes re-run, which
replaces every controller and moves the route a flow document carries without
touching any dependency edge; and a controller whose action set no longer
matches the previous index, which is how an action inherited from further up a
controller chain than the radius reaches still lands.

The radius rests on the graph, and the assembler can step into a unit the graph
holds no edge to (a lib class instantiated inside an action, say). So the run
also looks up the units its changed files define in the previous generation's
flow inverse (`flows/by_unit.json`, or the previous flow documents when an
older generation has none) and re-assembles every controller whose flows step
into one of them, re-extracted or not (#945). An inverse or document that
cannot be read stops the run instead of carrying a flow it cannot check.

After the index is rewritten, a **dedicated flow-artifact sweep** removes
every `flows/` document no index entry references. It validates against
`flow_index.json` and is deliberately separate from the unit sweep: flows/
holds neither units nor an `_index.json`, so the unit sweep's in-memory
contract does not describe it. The whole refresh is **fail closed**: a
genuinely absent family (no `flows/` directory, or an empty one — typically
an index built while the gate was off) skips the refresh, but a family that
holds any artifact is authoritative. A missing `flow_index.json` among
documents, a corrupt one, a failed rehydration, write, patch, or sweep
raises, and the raise aborts the run **before** the generation publish —
no generation bump, the preceding generation stays resolved and readable.
`woods:validate` applies the same corruption rule (a populated family
without its index is an error) and never demands `_index.json` from
`flows/`. The full extraction path is fail closed too: `precompute_flows`
raises before the manifest and generation publish.

## Refreshing one extractor on demand

`Extractor#refresh` re-runs named extractors wholesale against an
already-booted app. Incremental runs reach the whole-app extractors by trigger
path; this reaches them by name, for a caller that already knows what went
stale.

```ruby
# After editing config/routes.rb, or from a resident process that just reloaded
Woods::Extractor.new(output_dir: "tmp/woods").refresh(:routes)
# => { types: [:routes, :controllers, :mailers, ...], touched: [...], unknown: [] }
```

```bash
bundle exec rake "woods:refresh[routes]"
bundle exec rake "woods:refresh[state_machines,factories]"
bundle exec rake woods:refresh          # lists the valid keys
```

A direct call holds no writer lock of its own, so `Extractor#refresh` (like
`#extract_changed` and `#extract_all`) takes the index writer lock for its
publish step: the number check, the promotion of its stage, the generation
marker and retention all run under that lock. It waits for another writer as
the rake tasks do (`WOODS_LOCK_WAIT`, default 600 seconds). If the lock stays
held, the run does not publish and `raise_on_publication_failure!` raises.
Prefer `woods:refresh` or `Woods.extract!`, which hold the lock for the whole
run.

Any extractor key works, not only the whole-app ones, `refresh(:models)` is a
legitimate way to re-derive every model after a schema change. A routes refresh
cascades to `ROUTE_CONSUMER_EXTRACTORS` for the reason given above.
A refresh also re-runs a whole-app family whose rule matches a new file of a named family.
New means the family's own scope does not record the file yet; the rules are `PathDispatcher.whole_app_rules`.
So `refresh(:rake_tasks)` after a new rake file re-runs `test_mappings`.
`refresh(:factories)` after a new factory file re-runs `test_support`.
A file the family already records, edited or not, re-runs nothing else.
A named refresh does not certify inputs of a family nobody named.
Like an
incremental run, `refresh` rewrites the graph, `graph_analysis.json`, the
affected type indexes and the manifest, so the result is durable.

`refresh(:configurations)` derives `BehavioralProfile` from resolved
`Rails.application.config`. Its nominal `config/application.rb` source path is
not a separate configuration unit. Refresh assumes the caller already updated
the runtime; it does not rerun Rails initialization or apply database migrations.

## What a change actually requires: reload, restart, or neither

`Woods::ReloadPolicy` answers the question a resident process has to ask before
re-extracting: extraction reads the *runtime*, so "the file changed" is not the
same question as "what has to happen before re-reading it is worth anything".

| Action | Path classes | Why |
|---|---|---|
| `:reextract` | `config/locales/**`, `db/migrate/**`, `db/views/**`, `db/seeds.rb`, `db/seeds/**`, `config/deploy.rb`, `config/deploy/**`, `config/importmap.rb`, `lib/tasks/**`, every `config.rake_task_paths` file and the Ruby under its directories (`rake/**` by default), `lib/generators/**`, `spec/**`, `test/**`, `app/views/**` (non-Ruby), schedule files, `package.yml`, `packwerk.yml`, GraphQL operation documents under `config.graphql_document_paths`, YAML under `config.config_file_paths` that boot does not capture, JavaScript modules under `config.javascript_paths`, and Markdown under `config.documentation_paths` | Woods reads bytes. No constant involved. |
| `:reload` | `app/**/*.rb`, `lib/**/*.rb` (outside `tasks/`, `generators/`), `config/routes.rb`, `config/routes/**` | An autoloaded constant changed; introspecting the old class would be a lie. |
| `:reextract` (from configuration) | `.rb` files under `config.test_support_paths` outside `spec/` and `test/`, such as `features/support/**` | Test support is read as bytes. The defaults are already under `spec/` and `test/`. |
| `:reload` (daemon, from the index) | `<declared root>/**/*.rb` for each explicit or Rails-discovered source root in the published manifest | The classifier is root-blind so it runs without an index; the daemon, launcher, hook task and plugin predicate read the declared roots from the manifest (F15). |
| `:restart` | `Gemfile`, `Gemfile.lock`, `.ruby-version`, `Rakefile`, `config.ru`, root gemspecs, `.env*`, application/boot/environment files, initializers/environments/credentials, database/schema files, `config/settings*.yml`, and boot-captured service YAML | Captured at boot. Rails' reloader re-runs none of it. See the exact list below. |
| `:restart` (daemon, from its own boot) | Ruby under `config/` the watch daemon's process loaded at boot | Only the booted process knows which helpers it required; the classifier ignores generic `config/*.rb` so a fresh-process hook does not restart over files nothing loads (F3). |
| `:ignore` | everything else | Not extraction input. |

Documentation Markdown is the one class whose paths are configurable. A process
that has loaded the extractors (the watch daemon, the rake tasks) classifies it
from `config.documentation_paths`; a process that has not classifies the
default roots.

The watch daemon applies two escalations on top of this table: a `:reload`
path becomes `:restart` when the app cannot reload (`config.enable_reloading =
false`) and, included in Woods `2.2.0`, when the once loader owns the file
(`config.autoload_once_paths`), whose constants `reload!` never replaces. The
classifier itself stays loader-blind so it can run in a fresh process without
Rails; see [WATCH_DAEMON.md](WATCH_DAEMON.md#restart-triggers).

The `:restart` set is drawn generously on purpose. Rails' reloader replaces
autoloaded constants and nothing else, it does not re-run initializers,
re-resolve `Rails.application.config`, or rebuild the schema cache, all of
which Woods captures (`BehavioralProfile`, `MiddlewareExtractor`, model column
data). `rails/spring`'s staleness bugs came from under-scoping exactly this
set.

The exact additional boot-captured YAML set is `config/settings.yml`,
`config/settings/*.yml`, and `config/{cable,storage,sidekiq,puma,cache,queue}.yml`
(including `.yaml` spellings). Scheduled-job sources such as
`config/recurring.yml`, `config/sidekiq_cron.yml` and `config/schedule.yml` remain
`:reextract` inputs, not restart triggers. `config/sidekiq.yml` is both: Sidekiq
reads it at boot, so it stays a restart trigger even though its
`:scheduler: :schedule:` section is a scheduled-job source.
`lib/woods/reload_policy.rb` is authoritative.

Two version-sensitive behaviours sit *behind* the classification rather than in
it, and belong to whoever implements the reload step:

- `ActiveSupport::DescendantsTracker` internals changed across Rails 6.0–8.x, so
  a reload can leave stale entries in a descendants set. Discovery-based
  extraction must re-read descendants *after* the reload completes, never
  across it.
- A schema change needs `reset_column_information` plus schema-cache
  invalidation to become visible. It is classified `:restart` rather than
  `:reload` because getting that right in-process is subtle and schema changes
  are rare.

`Watch::Daemon` consumes the policy on every cycle: `classify_all` decides what
the batch demands, and `paths_requiring(:restart)` names the offending paths in
the restart message a supervisor sees. See `docs/WATCH_DAEMON.md`.

The one-shot `woods:incremental` task also uses the shared `InputRules` decision
before relevance filtering on revisions containing #588. Run it in a fresh
Rails process with migrations already applied: `db/schema.rb`,
`db/structure.sql`, and other restart inputs select full extraction, including
when mixed with ordinary model edits. A migration source file alone retains
its existing file-extraction classification; Woods does not apply migrations.

The direct `Extractor#extract_changed` API and optional embedded
`pipeline_extract` incremental mode cannot establish a fresh boot. They refuse
restart-sensitive batches before creating a payload and instruct the caller to
run `woods:extract` in a fresh Rails process. With the MCP Tasks extension this
is a failed task, and the prior generation stays active. Calling a full
extraction on an already stale embedded runtime does not refresh that runtime.

## Running the differential harness

The real ActiveJob/AMS and fresh schema-task probes have a separate optional
bundle and run in their own processes (also in the Rails 7.2 CI row):

```bash
BUNDLE_GEMFILE=gemfiles/serializers.gemfile bundle install
WOODS_RUN_BOOTED_APP=1 BUNDLE_GEMFILE=gemfiles/serializers.gemfile \
  bin/rspec spec/integration/incremental_runtime_spec.rb
```

`spec/integration/incremental_equivalence_spec.rb` is the oracle. It boots the
`spec/dummy` app against a tmpdir copy, applies randomized
create/modify/delete/rename sequences, and compares the maintained index to a
cold full extraction at every step. It runs on every Rails-matrix row of
`main` and version tags at 60 operations x 3 seeds; pull requests run the
security-supported Rails rows at 8 operations x 1 seed.

```bash
# Full depth: 60 operations x 3 seeds
WOODS_RUN_BOOTED_APP=1 BUNDLE_GEMFILE=gemfiles/rails_8.0.gemfile \
  bundle exec rspec spec/integration/incremental_equivalence_spec.rb

# Soak run
WOODS_RUN_BOOTED_APP=1 BUNDLE_GEMFILE=gemfiles/rails_8.0.gemfile \
  WOODS_DIFF_OPS=1000 WOODS_DIFF_SEEDS=1,2,3,4,5 \
  bundle exec rspec spec/integration/incremental_equivalence_spec.rb -e randomized

# When a truncated delta isn't enough to see what moved
WOODS_DIFF_BRIEF=4000 ...
```

Seeds are fixed, so a failure reproduces.
`IndexComparison::MASKS` declares every exclusion once with its reason; a self-check proves each is as wide as declared.
`WOODS_DIFF_MASKS=1` prints the masks in effect on a green run too, and `WOODS_DIFF_MASK_SEED` reseeds the self-check.

**Run it before and after any change to the incremental path.**

## Profiling fixed costs

Set `WOODS_PROFILE=1` to time extraction phases. Git enrichment and unit JSON
finalization are separate from incremental re-extraction; runtime discovery,
whole-app reruns and pruning appear under `reconciliation`. `payload sync`,
`publish` (the generation pointer write), and `payload prune` (retention) are
separate, additive phases. Older versions included sync and retention inside
`publish`, so do not sum those older lines without subtracting nested sync.

`[profile total]` reports time inside the extraction call, including setup and
failed runs. It is not another phase to sum. Compare it with phase durations
to find unaccounted work; each line rounds to hundredths of a second. Rails
boot, Bundler and watch reload work outside the call require separate wall
measurements. Do not infer that all unaccounted time is boot.

Set `WOODS_PROFILE_OUT=/path/to/profile.json` to write a structured JSON
report at the end of `extract_all`, `extract_changed`, or `refresh`.
Each report records per-phase and whole-run wall time, CPU time, object
allocations, GC counts, and `extractor_timings`, and is exposed in-process
through `Woods::Extractor#last_profile` (nil when profiling is disabled).
Compare two raw JSON receipts with `ruby script/profile-compare BASE.json CAND.json`.

Per-family extractor time needs no flag: every run records the wall seconds
each extractor family spent (per file or wholesale, whichever the run reached)
in the manifest's `extractor_timings` and ends the task output with a sorted
`Extractor timings (...)` line. See [manifest extractor
timings](PUBLISHED_INDEX.md#manifest-extractor-timings). Those seconds sit
inside the `extraction`, `re-extraction` and `reconciliation` phases, so do not
add them to the phase lines.

Both full and incremental runs currently seed the prior payload. Cloning uses
per-file hardlinks (or copies where links are unsupported); updated files are
replaced atomically, preserving previous generations. Full-run carry-forward
and generation retention remain unchanged. The seed walker classifies each entry
once, avoiding duplicate file metadata lookups; it still links each file
separately. Generation directories remain independent, so pruning an old generation cannot remove a newer one's files.
Compare repeated runs on the actual index filesystem before attributing latency
to extraction or changing the index layout.

For a repeatable component comparison from a source checkout:

```bash
# BENCH_ROOT is an existing scratch parent on the index filesystem.
# The script creates and removes only its own temporary directory there.
BENCH_ROOT=/path/on/index/filesystem WOODS_SOURCE=/path/to/baseline \
  ruby bench/payload_seed.rb
BENCH_ROOT=/path/on/index/filesystem WOODS_SOURCE=/path/to/candidate \
  ruby bench/payload_seed.rb
```

The benchmark clones 8,335 synthetic 2 KiB files across 35 directories, checks
file counts and bytes outside timing, and reports seven samples plus medians.
This measures the seed component only; it does not boot Rails or establish an
end-to-end host improvement. Filesystem metadata latency and the copy fallback
can dominate differently from local hardlink results. A first full extraction
has no previous payload, so include a repeated full run when measuring seed cost.
Full seeding also preserves on-demand framework units when framework extraction
is disabled, and non-JSON files in existing type directories; dropping the seed
wholesale would change that behavior.

### Review an extraction performance change

1. **Pick one workload.** Write down what should get faster and what result would disprove it.
   Record both Woods revisions, Ruby and Rails versions, database adapter, application revision, and exact edit.
   Treat a method-body edit, a new constant, and a day of edits as different workloads.
2. **Measure the whole command.** Use the same machine, fixture, configuration, and index filesystem for both arms.
   For each incremental attempt, restore the same starting app state and published index before applying the edit.
   Alternate baseline-first and candidate-first pairs to reduce run-order bias.
   Time from launcher invocation to exit, including boot and publication.
   Keep setup and independent verification outside the timer; compare resident cycles separately.
3. **Profile a separate run.** Start with the built-in phase and extractor timings above.
   If using a profiler, confirm one untimed pass through the real launcher writes fresh, readable output.
   A missing profile invalidates the diagnostic, not the correctness check.
   Keep source text, raw SQL, and bind values out of shared artifacts.
4. **Confirm the win without the profiler.** Compare the resulting incremental index against an independent full rebuild
   of the same edited tree, using the [differential harness](#running-the-differential-harness) where applicable.
   Check the affected public behavior if the change can alter what consumers see.
   If the change touches publication, check that a failed rebuild leaves the last good index intact.
5. **Report what the comparison supports.** Give the paired timings and their spread, not just the fastest run.
   Retain failed or invalid attempts and explain any exclusions.
   Note memory or complexity tradeoffs and which workloads or adapters were not tested.
   A component benchmark explains one cost; it does not establish a whole-command speedup.

The performance specs in `spec/performance/` still serve as regression guards.
Use this checklist for a performance claim, not as another gate for routine changes.

### Choosing full versus incremental for CI

Measure repeated full and representative-day incremental runs with
`WOODS_PROFILE=1` on the same resulting application tree, configuration and index
filesystem. Restore the same baseline index before each incremental trial;
otherwise a second trial may be a no-op. Include Rails boot in both wall times
when comparing separate task invocations, and compare resident watcher cycles
separately. Validate each resulting index with `woods:validate`.

Use full extraction for that workload when its median wall time is no greater
than the representative incremental run. There is no universal changed-file
threshold: shared dependencies and whole-app extractor triggers change the work
per file. Re-measure after substantial application or Woods changes. A fast leaf
edit does not establish that a day of commits is below the crossover.

## Boundaries and open work

- **Reloaded deletion is supported.** The resident watcher reloads changed
  constants before discovery-set reconciliation, so deleting a class-backed
  file removes its unit. A caller using the lower-level incremental API without
  the watcher must ensure the Rails runtime has been reloaded first.
- **Identifier identity is typed.** Units of different types that share an
  identifier remain separate graph nodes. Two source files that produce the
  same type+identifier are not representable; full extraction fails closed
  with both source paths instead of publishing a glob-order tie-break (resolved
  B-063). Same-file re-derivation remains a legitimate deduplication case.
  **Included in Woods 2.1:** incremental extraction and targeted refresh enforce
  the same collision refusal (#561), preserving the prior published generation.
  Distinct unit types in separate extractor directories remain independent.
  A retained source can move when the old file is confirmed absent and the new
  file exists; two conflicting sources produced within one run always refuse.
  Complete wholesale replacement can relocate an owner, such as framework
  source after a gem upgrade. Partial runtime discovery cannot grant that authority.
  Correct the producer or declarations, then retry the complete failed batch.
  A watcher retains failed paths and reports degraded status until corrected.
- **Class-based units are never swept**: see [Deletion](#deletion) above for
  why (the `SchemaMigration`/`InternalMetadata` convention-path case).
  Deleting a class-based unit therefore requires either the caller naming the
  path or the discovery-set reconciliation above; the sweep never infers it.
- **Git metadata for untouched units.** An incremental run refreshes
  `metadata.git` on the units it wrote. A unit nothing touched keeps the git
  metadata from the last run that did, which goes stale as commits land on
  other files. The same holds for the node attributes `commit_count` and
  `change_frequency` that feed the `volatile_dependencies` report.
- **The commit table follows HEAD on every run.** `git_commits.json` is not
  patched per unit: every run, full, incremental or refresh, compares the
  published table's `head`, `since`, bounds, indexed-path digest and
  `history_rewrites` (replace refs and grafts) with its own and rebuilds the
  whole table from one history walk when any differs, so it matches a full
  extraction of the same tree and HEAD even when no indexed file changed.
  A run that cannot read the replace-ref and graft state always walks, and a
  table written before `history_rewrites` existed is rebuilt once, so the
  first run after upgrading walks history.
  A normal `woods:extract` keeps a table that still matches; a clean
  extraction (`woods:clean` first, or a fresh output directory) forces the
  walk. A changed table alone publishes a generation. A run without readable
  history withdraws the table instead of keeping a stale one. See
  [Index layout](INDEX_LAYOUT.md#commit-table).
- **View partial targets are fixed when the rendering template is extracted.**
  A render edge is resolved against the partial files on disk and the
  rendering controller's runtime `_prefixes`. Changing a controller's
  superclass does not re-extract the templates under it, and creating a
  partial that a template already renders, under another engine's extension
  or a parent controller's directory, does not retarget the existing edge.
  Editing the rendering template, or a full extraction, picks up both.
- **Git status changes alone do not re-extract a configuration source.**
  Configuration sources (configuration files, `config/routes.rb` and its
  `config/routes/*.rb` draw files, boot and root Ruby, generators) that Git
  ignores or does not track are skipped and reported. The check runs when a
  changed path is dispatched, so a transition that changes only Git status,
  and not the file, never reaches it:
  - `git add` of an untracked configuration file leaves its unit missing.
  - `git rm --cached` plus a `.gitignore` entry leaves the old unit published.
  - An untracked `config/routes/*.rb` draw file stays unindexed after it is
    added to Git.

  A full extraction picks up all three.
- **Lexically resolved targets are fixed when the referencing unit is extracted.**
  A GraphQL unit's relative constant path, and a model's polymorphic interface
  name, are resolved against the constants loaded at that moment. Deleting or
  changing a resolved target re-extracts its dependents. Creating a constant
  that an existing relative reference or interface name would newly resolve to
  does not re-extract the referencing unit. Editing that unit, or a full
  extraction, picks it up.
- **Snapshots stay full-extraction-only.** They hash the full unit set, and an
  incremental run only holds changed units in memory.
- **A divergence floor is still worth keeping.** Incremental correctness is a
  ratchet, not a proof: schedule a periodic full extraction and gate on
  `woods:validate` so any undiscovered drift has a bounded lifetime.
- **Phases 1–4** of #164, a public single-extractor re-run API
  (`Extractor#refresh`), the resident `woods:watch` daemon, an MCP freshness
  contract, and multi-worktree operation, all landed alongside this work
  (B-064, resolved). `docs/WATCH_DAEMON.md` covers them, including the parts
  that remain unmeasured.

## Source-reference baseline and upgrades

**Included in Woods 2.1.** Older indexes remain readable.
Writers with the [source-reference expansion](EXTRACTOR_REFERENCE.md#constant-source-references)
require one full `bin/rails woods:extract` before incremental extraction or
targeted refresh can update an older index without its reference cache. Follow
with `bin/rails woods:validate` using the application's normal task launcher.

`source_references.json` is internal writer state in the published payload.
Preserve it with the complete payload when copying an index. Missing/incompatible
cache state or unverified retained source stops publication with a full-extraction
diagnostic. Reconstruct it by running a full extraction; do not manufacture a
cache or delete it to bypass the check. The preceding generation remains active.
The watcher preserves failed batches but does not automatically repair this
baseline: establish the full baseline before resuming incremental maintenance.

### Incremental readiness

`woods:validate` answers whether a reader can use the index, so an older index
keeps passing it. It also prints a separate line, `Incremental: ready` or
`Incremental: needs full extraction (<reason>)`, and `woods_status` reports the
same as `index.incremental` (`{ready:, status:}`). Reasons include a legacy flat
layout, a 1.x writer, an unreadable manifest, a missing, malformed or
incompatible `source_references.json`, and a baseline whose full extraction
could not read the database schema (`schema_readability` in the
[manifest](PUBLISHED_INDEX.md#manifest-schema-readability)).
An incremental run over that baseline would keep every model it does not
re-extract without columns, so `woods:incremental` and `woods:refresh` refuse it
until a full extraction runs with the database prepared.
The reverse is decided by the run: over a readable baseline, a run that rewrites
models, table units or view units while the live database cannot be read
refuses, and the active generation stays in place. The cache is read through the same
reader the writer uses. A malformed cache stays reader-valid and reports not
ready; restoring the bytes reports ready again.

Readiness covers the baseline on disk. Refusals that depend on the live
configuration or current source bytes (a changed extraction fingerprint or
`source_reference_callers`, an unverifiable source file) are still decided by
the run, which refuses before publishing and leaves the active generation in
place. The refusal messages point back to `woods:validate`. `woods_status`
memoizes the result per served generation (dropped on reload), so the cache is
parsed once per generation. Restoring cache bytes inside one generation shows up
after the next reload or generation change.

The development constant-span writer uses cache format 10. It requires validated
line, byte column and byte length for every candidate, and records the
[caller policy](CONFIGURATION_REFERENCE.md#source-reference-callers) that
produced its edges. It also retains optional syntactic method selectors on
constant receiver candidates, including unresolved ones. Format 7 adds the
class-body declaration macros (associations, callbacks, scopes) with the
position of each literal symbol argument. Format 8 adds the `mixin` tag on
constants passed to a receiverless `include`, `extend` or `prepend`.
Format 9 publishes those mixins as `include` and `extend` edges instead of `code_reference` edges.
Format 10 retains literal registry candidates and handler hints so unchanged owners can gain or lose registry edges.
A format 9 or earlier cache, or one written under a different
`source_reference_callers` value, is an incompatible baseline: run one full
extraction after upgrading and after changing that option.
The run refuses an older format only when the index holds a model, controller, service or other class-based unit
whose Ruby file is under `app/` or `lib/`.
An index without such a unit runs on with an empty cache baseline.
Unchanged source identities otherwise reuse cached analysis; accepting an older format
would leave registry evidence missing from unchanged callers. Missing optional fields in
a format 10 record are valid but do not prove semantic completeness: bare reads
have no selector, and contract tests establish expected presence on receivers.
Updating only a reader does not enrich an existing generation.

Static and ambiguous constant spans and declaration spans are resolved again on
every run against the current typed registry, like verified ones, so a target that
appears, disappears or gains a second type moves a span between `verified`,
`static` and `ambiguous` without a source change. They never add a dependency
edge. `metadata.methods`, and each callback's and filter's `declaration` (#817, #820), are computed
from the unit's final published source whenever a unit is written, by the full
and the incremental writer alike; a unit
retained unchanged keeps the table it was written with, so a generation written
before this field existed gains it only for re-extracted units. Run one full
extraction to publish it everywhere.

Span metadata and dependency edges are recomputed separately. Unchanged callers
can gain or lose spans when a target arrives, disappears or becomes ambiguous,
even when an extractor-owned edge remains unchanged. A metadata-only rewrite
preserves the unit's extraction timestamp, Git facts and chunks, and replaces
seeded files atomically so the prior generation's bytes remain intact. An exact
no-op preserves unit bytes. Retention comparison treats spans as pass-derived;
the full/incremental equivalence oracle still compares serialized span metadata.
Selector-only caller edits likewise update spans when coordinates, typed targets
and graph edges stay fixed. Source edits can update the normal source, hash and
extraction fields; exact metadata-only preservation applies to unchanged callers.
Changing a target's method definition does not change the caller's recorded
syntactic selector or establish that the selector is callable.

This also tightens scoped refreshes: if a retained reference-bearing Ruby unit's
source changed outside the selected batch, the writer refuses to combine its old
runtime facts with references resolved from the new source. For example,
`woods:refresh[events]` cannot adopt an edited service unit. The prior generation
stays active and can report `drifted`; use a full extraction to establish a
consistent baseline. Omitted non-reference inputs, such as a view changed before
capture, retain the existing per-consumer freshness behavior.

A source change during reference analysis or final verification also prevents
publication. Correct source errors and retry the complete batch against a stable
tree. Reference-only edge updates do not refresh a retained unit's runtime
metadata, extraction timestamp or Git history.

Whole-extractor failure reporting (#584) is included in Woods 2.1; verify the
writer revision before relying on it. If a selected whole-app extractor cannot
be initialized or raises before replacing any units, incremental extraction and
targeted refresh fail without advancing the published generation, even when
other extractors succeeded. Correct the logged cause and retry the complete
changed-file batch or refresh selection. The existing refusal after a
replacement has begun writing remains in place.
