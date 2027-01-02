# Source freshness

`woods_status.index.source_freshness` compares the served generation's captured
application inputs with source bytes visible to the reader. It is separate from
index age, HEAD equality, daemon liveness and external database/runtime state.

This capability is included in Woods `2.0.0`. Check the installed gem's
`woods-extract --help`, `rake -T woods:source_status`, and `woods_status` schema
before using it; upgrading the plugin alone does not upgrade Woods.

## Read the result

| State | Meaning | Next step |
|---|---|---|
| `current` | All covered inputs match their consumer baselines, with a verified fresh boot boundary and complete checks. A dirty checkout can be current. | Use the indexed facts within the coverage below. |
| `drifted` | At least one captured input differs, was removed, or a relevant input was added. | Inspect the changed paths; choose a full run or a justified targeted refresh. |
| `unavailable` | **Included in Woods 2.1:** source evidence exceeded its serialized-size limit; the code index was published successfully. | Inspect `unavailable.size_bytes` and `unavailable.limit_bytes`; another full extraction will not reduce this size. |
| `unknown` | Evidence is incomplete: for example an old index, missing source/key, scan limit, opaque symlink directory, or unproved boot/consumer boundary. | Inspect `reasons`; use a deep check or fresh full capture as appropriate. |

Drift can coexist with incomplete coverage. `reasons` reports both; absence of a
listed change never proves an omitted input is unchanged. `complete` describes
capture/traversal completion, while boot and consumer qualifications remain in
`reasons`. `counts` contains total observed added/changed/removed paths; each
`changes` list contains at most 30 paths and `truncated` marks longer lists.

**Included in Woods 2.1:** `comparison_complete` also identifies whether the
previous consumer baseline can establish additions. A missing or incompatible
baseline stays unknown; it does not make every visible file an addition. Files
not reached by an incomplete scan are not reported as deleted. Matching paths
with different captured identities still prove drift. An unreadable entry leaves
coverage incomplete while scanning continues through accessible siblings.

```json
{"source_check":"deep"}
```

Pass this to `woods_status` for an explicit five-second content scan. The default
`quick` scan has a 250ms budget, counted from the start of the check: reading
the manifest and preparing the walk come out of it, so a quick check costs about
its budget. The walk reads Git's index and ignore rules once per check (two
`git` processes) to classify configuration sources, rather than once per file. Both read and HMAC source bytes; there is no
stat-only `current` shortcut, so same-size/same-mtime edits are detected. Limits
also cap traversal at 50,000 visited files and 128 MiB read. Budgets are checked
between filesystem operations; an operating-system read that itself stalls can
outlast the scan deadline. A limit produces unknown coverage, never current.

`coverage` says how much of the captured baseline a check got through:
`recorded_files` is the number of distinct paths the generation recorded, and
`verified_files` is how many of them this check read with an unchanged
identity. When a check stops at a limit with no added, changed or removed path,
a caller can report "no drift in `verified_files` of `recorded_files`" instead
of a bare unknown. The state is still `unknown`: an unread file may have
changed, and a new file under an unread directory may exist.

The result is tied to the **served** generation, including a reader holding an
older generation during a concurrent publication. It is recomputed on each call;
a source edit does not require an index generation change to become visible.

**Included in Woods 2.1:** `recommendations` separates recovery actions:

- `deep_check`: the quick reader reached its time limit; request one deep check.
- `inspect_source_scan`: inspect `verification_reasons`, permissions, source
  mapping and scan limits; a deeper scan cannot repair unavailable inputs.
- `inspect_source_limits`: source freshness is unavailable because evidence exceeds its size limit; the code index remains usable.
- `fresh_capture`: the captured baseline, boot or consumer evidence is incomplete;
  fix the reported cause and run the launcher in a fresh process.
- `map_source_root`: the root the index recorded is not a directory where the check runs, and no other root stood in.
  This is the usual result for an index extracted in a container (root `/app`) and read by a server on the host.
  Launch the server where the recorded root exists (through the container),
  or set `WOODS_SOURCE_ROOT` in the server's environment to the path of the same checkout on this machine.
  Another extraction records the same root, so `fresh_capture` is not returned with it.
  The result also carries the same advice as text in `root_advice`.
  See [a checkout served under another path](#a-checkout-served-under-another-path).

Several recommendations can apply together. `verification_reasons` describes the
current reader scan; `reasons` also retains capture failures. A quick reader limit
alone does not require rebuilding the index.

## Establish a fresh baseline

Run the launcher through the application's installed bundle:

```bash
bundle exec woods-extract full
bundle exec woods-extract incremental app/services/checkout.rb app/views/orders/show.html.erb
bundle exec woods-extract refresh routes controllers
```

`--root PATH` selects the application root. `--output PATH` selects the index
(default `WOODS_OUTPUT`, otherwise `tmp/woods`); relative output paths resolve
under the application root. Repeat `--source-root PATH` to include additional
application-relative directories used by custom loaders. Use the same declaration
on subsequent launcher runs. Included in Woods `2.2.0`, a Ruby file under a declared
root is incremental input for the launcher, the hook task (`woods:hook_refresh`,
the plugin hook, `woods:incremental`) and the watch daemon, and an incremental
run that consumes it refreshes its declared-scope identity, so `woods:source_status`
returns to `current`. Earlier releases dropped such an edit with no output (the
daemon only when nothing under `app/` shared its debounce window); on those,
`woods-extract --source-root PATH refresh <type>` or a full run updates the unit.
After Rails boots, Woods also discovers application directories registered with
Rails autoloaders or configured for autoloading or eager loading. It records
these roots in the manifest so later readers can recognize them without Rails.
Automatic discovery skips roots whose configured or resolved path the default watcher ignores.
Examples include `tmp/domain`, `public/assets/models` and `packs/.hidden`.
For preboot verification, pass `--source-root` for each additional directory or
a common parent. If Rails discovers more roots than the launcher captured,
Woods scans again after boot and reports unverified boot coverage.

The hook task prints one stderr line naming any Ruby path it dropped and the
roots it knows. Paths are separate arguments, preserving spaces,
commas and newlines. Refresh accepts known extractor names. Invalid arguments
fail before extraction; the launcher propagates the child's failure or daemon
stand-down exit 75. Split oversized incremental batches or choose full.

For an application with a custom `config.output_dir`, **always pass the matching
`--output PATH` or `WOODS_OUTPUT`**. The launcher cannot evaluate Rails configuration
before capturing its boot inputs. In Woods 2.0.0, its implicit `tmp/woods` default
overrides custom configuration and can create a second index.

**Included in Woods 2.1 ([#591](https://github.com/lost-in-the/woods/issues/591)):**
an implicit default no longer injects `WOODS_OUTPUT` into Rails boot. The task
compares finalized configuration with that preboot default and refuses a mismatch
before extraction, naming the configured path and explicit output remedy. An
initializer using `ENV.fetch('WOODS_OUTPUT', custom_path)` therefore retains its
configured default for this check. Explicit CLI/environment output still overrides
configuration and binds capture, key and publication to the same directory.
The refused launch may already have created a private key under `tmp/woods`, but
publishes no generation there and preserves the configured index's generation.

The launcher captures source before a **fresh child** evaluates its Gemfile,
Rakefile, Rails boot and eager loading. A private one-use handoff binds the capture
to root, output, action, rules, nonce and parent process. The root binds to its
physical path on both sides (the launcher resolves `--root` with `File.realpath`
before capturing; the child resolves its own root the same way), so a symlink
alias passed to `--root` verifies the boot boundary; included in Woods `2.2.0`,
earlier releases published `boot_verified: false` for an aliased root with no
warning. A handed-off capture the child cannot consume is reported once on stderr
as `woods-extract: launch handoff discarded (<binding>)`, naming the binding that
failed and never its value, and that run publishes `boot_verified: false`. It
waits for the child and removes the handoff when the child exits. Source is
checked again before publication. In Woods 2.0.0, edits during boot/extraction retain the earlier
identity and are reported in the new generation, rather than being silently
adopted as a current baseline.

**Included in Woods 2.1:** the
[constant-reference writer](EXTRACTOR_REFERENCE.md#constant-source-references)
requires verified source for its graph evidence. Source changes after capture,
during boot or extraction, refuse publication while reference enrichment
participates. The final verification also checks covered non-Ruby inputs. The
preceding generation remains active instead of publishing a new drifted
generation. Retry against stable source in a fresh process. The existing
generation can still report drift through `woods_status`.

Existing Rake tasks, direct `Extractor` calls and the watch daemon remain usable.
Their post-boot capture is marked `unverified_boot_boundary`; current bytes alone
cannot prove what a previously booted Rails process consumed. A fresh launcher
full run replaces that uncertainty. Hooks continue their existing refresh flow;
enabling hooks does not implicitly restart or replace a daemon.

## Scope and partial extraction

Coverage follows the shared file/whole-app dispatch rules and reload policy:
application and lib Ruby, known views/locales/tests/packages/schedules/schema and
boot configuration. Boot coverage also includes `Rakefile`, `config.ru`, root
gemspecs and otherwise-unclassified Ruby helpers under `config/`; included in
Woods `2.2.0`, the first three restart the watch daemon when they change, and a
`config/` helper does when the daemon's process loaded it at boot (earlier
releases captured them for drift reporting only).
Normal generated/hidden directories are pruned before traversal, using the watch
scanner's exclusions. Explicit source roots override generic exclusions; the
index output is always excluded. Contained file symlinks are checked for stable
resolution; directory symlinks and escaping/unreadable inputs leave uncertainty.

**Included in Woods 2.1 (#653):** supporting writers scan
directory links under their logical application paths, preserving independent
aliases. Static files with no input consumer do not prevent publication merely
because a parent directory is a symlink. Entries in an external linked directory
may be enumerated to determine scope, but an input file must resolve inside the
application root before Woods opens its contents. Package files are inputs even
outside `app/` and `lib/`; an external package file still refuses verification.
Directory cycles, links that change during scanning, unreadable entries and scan
limits keep evidence incomplete. Output-directory aliases are pruned. Run a fresh
full extraction after upgrading to establish the updated capture rules; do not
replace valid links or disable source verification to work around an older writer.

**Included in Woods 2.1:** source paths use UTF-8 bytes even
when the process locale is `C`. A filename with invalid UTF-8 bytes produces
`undecodable_source_path` and incomplete coverage; directory entries with those
names are pruned. Diagnostic labels escape the original bytes and are bounded.
The watcher skips these entries, and reference verification retains the preceding
generation. **Included in Woods 2.1:** the publication refusal names the reason
and up to three escaped, bounded path labels, including entries outside source
consumer scopes; it never includes file contents. Rename the affected entries to
valid UTF-8 names before a fresh capture. Explicit root/output paths with invalid UTF-8 bytes are rejected as
configuration errors.

Every consuming scope keeps its own identities. An events scan can reread a
service file while its service unit remains untouched; refreshing events does
not certify the retained service unit. Successful file/whole-extractor work
updates only its scopes, including negative results and confirmed deletion.
Dispatch rules identify potential consumers, rather than promising that every
matching family runs for every edit. A family skipped after its relevant facts
compare equal keeps its previous source identities. For example, a body-only
edit under `app/models/concerns/` can leave table ownership unchanged, so the
table family is skipped and `whole:database_tables` retains that file's previous
identity. Model and concern units can still equal a full extraction. This
conservative provenance difference does not establish a unit-content mismatch.
A new file the table rule matches is still recorded in `whole:database_tables` when the family is skipped.
The skip is proved: no schema input changed, and the live table ownership equals the published one.
A re-run would write the published table units again, so recording the file is what that re-run would record.
A file already recorded keeps its previous identity, so its edit still reads as changed.
Do not refresh a skipped family's identity merely because another consumer read
the file. A verified full launcher run establishes a new complete baseline.
Unchanged scopes keep their earlier baseline. A file can therefore remain
`drifted` after an incremental task or hook re-extracts it: its file-extractor
scope may be current while retained `runtime` evidence still refers to the old
source. Known differences take precedence over the accompanying uncertainty;
`unverified_boot_boundary` does not hide them. Inspect the reported scopes and
use a fresh verified full launcher run when all reflected facts need a new
baseline. An ordinary unverified full run cannot establish verified freshness.
Boot inputs advance only on a full run. Partial runtime changes retain an explicit `runtime_consumption` uncertainty
when Woods cannot prove every retained reflected fact was re-serialized. Named
framework refreshes do not certify unrelated application inputs. A handled
extractor error retains an explicit `extractor:<name>` uncertainty even if the
extractor returns an empty result. Successful consumers keep their own evidence;
a later full run without that failure can replace the uncertainty.
In the Woods 2.1 reference writer, successfully returned models
also retain their individual source evidence when another model fails. An
optional framework model with a missing table therefore does not prevent
unrelated incremental work; the model-extractor uncertainty remains visible.
If an older writer already published a baseline without that individual evidence,
run one full extraction after upgrading to rebuild it.

With the **Woods 2.1 reference writer**, an edited Ruby service
retained by an events-only refresh instead prevents publication: its current
source cannot certify its older runtime facts or cached reference resolution.
See [reference baseline recovery](INCREMENTAL_EXTRACTION.md#source-reference-baseline-and-upgrades).
Omitted non-reference inputs retain their earlier consumer identity. The watcher
keeps failed work for retry; it does not expand an incomplete batch or rebuild a
missing reference baseline automatically.

Custom loader source outside captured roots, missing eager-load coverage and
uncaptured application-owned unit paths remain unknown. This is application
source evidence: it does not certify external database schemas/data, remote
configuration, installed gem bytes, provider state or live runtime services.
**Included in Woods 2.1:** RubyGems installation metadata can establish that
loaded/unit source inside the application directory belongs to an installed gem,
including gems installed under `vendor/bundle`. Such files do not create false
application-coverage errors. A vendor-shaped directory alone is insufficient;
local path gems and custom loaders still need captured source roots. Explicit
`--source-root` declarations retain coverage even for installed gem directories.

## Containers and hooks

Run the launcher inside the application container when that is where the bundle
and source exist, for example `docker compose exec -T app bundle exec woods-extract full`.
An MCP reader must see the source and original private key; otherwise it reports
unknown. `woods:source_status` has no Rails environment prerequisite and uses the
same verifier without Rails initialization or provider work. Its optional
Base64-encoded JSON transport supports `output`, `root` (an explicit reader-side
source mapping), and `mode` (`quick` or `deep`).

**Included in Woods 2.1:** results expose `recorded_root` (writer location),
`checked_root` (the directory actually scanned), and `root_source` (`recorded`,
`explicit`, or `working_directory`). `current` applies only to that checked root.
The MCP IndexReader uses the recorded root while that path is a directory. For a
copied index, a current result about the original root says nothing about edits in
the copy. Run `woods:source_status` in the copy,
or provide an explicit `root` mapping. The task defaults to its process working
directory, including inside containers; launch it from the application root, not
an unrelated directory or a monorepo parent. Missing source remains unknown.

### A checkout served under another path

**Included in Woods 2.2:** when the recorded root is not a directory for the MCP
reader (the same checkout extracted at one path and served at another), the reader
picks the root to check in this order:

| Source | `root_source` | When |
|---|---|---|
| `WOODS_SOURCE_ROOT` | `explicit` | Set in the MCP server's environment. Checked as given. |
| Recorded root | `recorded` | The recorded path is a directory here. Same as before. |
| Application that owns the served index | `re_resolved` | The nearest ancestor of the index directory with `config.ru` or `config/application.rb`. The walk never goes past the checkout (the nearest `.git`) that holds the index. |

A re-resolved root is a guess from the index location, so it needs an **identity
tie** with the index:

| `config/application.rb` captured | It still has its bytes | Captured files verified | Tie |
|---|---|---|---|
| yes | yes | any | yes |
| yes | no | any, even all the others | no |
| no | n/a | at least one | yes |
| no | n/a | none | no |

`config/application.rb` names the application's module. So an unrelated app that
shares generated boilerplate elsewhere in `config/` does not tie, and the same
repository at another commit keeps the tie and reports its changes as drift.
`config/application.rb` is checked first so a quick check on a large tree can
establish the tie before its budget runs out inside `app/`.
`coverage.application_verified` shows whether it still has its captured bytes,
and `coverage.application_checked` shows whether the scan reached it. If a quick
check exhausts its budget before reading `config/application.rb`, it keeps the
budget-incomplete `unknown` result and recommends `deep_check` instead of
rejecting the root.

Without the tie, the result is `unknown` with `source_root_unavailable` and
`root_rejected: "no_identity_match"`, not drift.

**The tie is a heuristic.** It rejects a tree whose application file differs, or,
when no application file was captured, a tree where no captured file matches. An
unrelated tree with a byte-identical `config/application.rb` (or, without one, a
single matching captured file) still ties, and its differences are reported as
drift. `checked_root` and `root_source` always say which tree was checked. Set
`WOODS_SOURCE_ROOT` to name the root instead.

If no application owns the index directory, the result is `unknown` with
`source_root_unavailable`, as before.

In both `unknown` cases (no owning application, or no tie) the recommendation is `map_source_root`, with `root_advice`.
The state and reason are unchanged.
`fresh_capture` is not returned: another extraction records the same root.
`inspect_source_scan` is returned only when the scan reported a reason of its own, such as a file limit.
A recorded root that is a directory but cannot be read keeps `inspect_source_scan`.

Drift against a relocated root follows the same rules as any other check:

- a captured file that is missing or changed is drift;
- a new file is drift only when it would have been captured: it matches a consumer
  scope after the exclusions. A generated report, a log, a compiled asset, a file
  under `tmp/` or the index output, or an excluded hidden file never counts;
- a partial capture reports `unknown` with its reasons, never `current`;
- Git dirtiness proves nothing. A dirty tree can be `current`, and a clean one can
  be `drifted`.

Each result lists what it compared. `scope.consumer_scopes` names the consumer
scopes the generation captured, and `scope.declared_roots` lists the
`--source-root` directories. `exclusions` lists the skipped directories, whether
hidden entries are skipped, the hidden paths that are kept, and the index output.

The relocated check runs no `git` process. History (`history`) and Git enrichment
still read the recorded root, so they stay `unknown` when it is unreachable.
Saved-index answers are unaffected. The check runs on every `woods_status` call and
is never cached. Finding the owning application runs on every call, even when the
recorded root is reachable, and costs well under a millisecond. The scan costs
the same as a recorded-root check: a quick check stays within its 250ms budget.

The opt-in SessionStart hook uses `WOODS_HOOK_RAKE` and `WOODS_OUTPUT`, including a
Docker command prefix without requiring a host application bundle. It prints
an actionable drift or unknown warning and stays quiet for current evidence.
Its ten-second process deadline includes command startup; the scan uses quick
mode. Missing older tasks and failed/timed-out commands report unknown. Cancelling
Docker exec does not itself prove the process inside the container stopped.
A quiet session hook does not acknowledge deferred PostToolUse queue entries.
**Included in Woods 2.1:** unknown warnings use the returned recommendations,
including every applicable recovery action. A quick reader timeout advises a deep
check without requiring a rebuild. Older tasks without recommendations retain
the conservative generic unknown warning.

## Artifact and cost

Each atomic payload contains versioned `source_inputs.json`. It records a compact
identity table shared by per-consumer scope/path maps, root, rules fingerprint,
generation, coverage and scan metrics. All file identities use HMAC-SHA256 with
`<output>/.source-inputs.key`, a 32-byte, owner-only private file outside payloads.
Low-entropy secret-bearing input files receive the same protection as ordinary
source; no source bytes or raw secret hashes are added to this artifact. Do not
publish the key with an index. Missing, insecure or mismatched keys produce
unknown; Woods does not silently repair permissions or rotate keys. Independent
outputs have different identities and must be compared using their own keys and
consumer semantics, not raw manifest equality.

### Identity-key recovery

Verified launching refuses an unavailable, insecure or malformed
`<output>/.source-inputs.key`; it cannot establish verified capture without that
key. In Woods 2.1 diagnostics, the error names the path and safe
file requirements while reader reason codes remain unchanged. No key bytes are
printed and Woods does not chmod, chown, replace or rotate the file automatically.

Inspect the file and mount from the application environment. It must be a regular
file, not a symlink/FIFO, contain exactly 32 bytes, belong to the process's UID,
and grant no group/other permissions (normally mode `0600`). A host/container UID
mismatch requires correcting the selected runtime user or deliberately repairing
ownership of the known original key. Confirm the file belongs to this index before
changing permissions. Do not expose the key in logs or copy it into payloads.

If the original key is lost, replaced or cannot be trusted, retain the previous
index and establish a fresh full baseline in a new empty output directory with
the intended application user. Configure the writer and readers together.
Do not replace a key and assume the old generation now has valid source evidence.

Failed/no-op extraction does not advance the artifact's published generation.
Flat fallback and older indexes lack verified atomic source evidence.
`WOODS_PROFILE=1` reports `source capture` and `source verification` separately.
Capture allows up to ten seconds with the file/byte caps. The publication
recheck repeats the capture's work, so its time budget scales with that work:
50 ms per visited file plus one second per 4 MiB hashed, never below ten
seconds and never above 120 seconds. Machine load cannot turn an unchanged tree into a refusal, while the
file and byte caps still bound the work. Reader budgets are unchanged.

**Included in Woods 2.1:** the published manifest and private launcher handoff
have a 16 MiB serialized-size limit. If size alone exceeds that limit, extraction
continues and publishes the code index successfully with a loud warning and
bounded evidence: `state: "unavailable"`, reason `source_manifest_too_large`, and
`unavailable.size_bytes` / `unavailable.limit_bytes`. A launcher handoff above the
limit continues in a fresh child without claiming verified preboot capture.
Status, validation and hooks retain this limitation; they do not recommend an
identical full rebuild. Source freshness remains unavailable on subsequent
incremental runs until a full capture fits the limit.

Normal changed-file and Git-based incremental work continues. Unchanged
source-reference facts require both unchanged keyed source identities and exact
typed ownership in the validated, hash-bound reference cache from the same
published generation. Missing, corrupt or mismatched proof still refuses reuse.
The watcher retains a compact captured-tree fingerprint for catch-up only; that
fingerprint never establishes runtime freshness. Invalid evidence, failed writes
and source instability retain their existing publication safeguards.

Version-1 manifests remain readable. The optional `comparison_complete` field
supplements existing coverage errors; an unavailable manifest never claims
complete comparison coverage.

September 2026 fixture measurements: a pinned Writebook source tree (456 visited
files, 223 hashed, 233KB) completed quick scans in median 36ms native / 45ms on a
Linux container bind mount. Discourse (26,133 visited, 6,209 hashed, 56.4MB) needed
about 1.6–2 seconds; quick scans returned unknown, while five-second scans completed
traversal and still reported an opaque directory symlink. Native Ruby 4.0 and
container Ruby 3.4 differed, so these are a budget envelope, not a filesystem
speed comparison or a macOS virtiofs benchmark. Measure your own application;
a large or slow source tree may need a deep check. Rebuilding a verified baseline
does not remove the reader's time, file or byte limits.
