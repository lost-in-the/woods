# Published index layout for shell and Python readers

Read `generation.json` at the configured index root, then read every structural
artifact from the payload it names. Do not require `dependency_graph.json` or
`manifest.json` at the root, and do not choose the highest directory in `payloads/`.
A directory can be present before its generation is published.

This is the filesystem contract for consumers without the Woods gem. Ruby callers
can use [Woods::PublishedIndex](PUBLISHED_INDEX.md). These examples require a
Woods 2.x payload index and a filesystem that supports the shared `flock` protocol
below. They deliberately reject legacy flat indexes instead of claiming an atomic
snapshot from them.

## Entry point and files

A typical structural index looks like this; optional entries need not exist:

```text
<index root>/
├── generation.json
├── payloads/
│   ├── .stage-43-<token>/          # a writer's private stage; never a generation
│   └── gen-42/
│       ├── manifest.json
│       ├── source_inputs.json          # optional on older indexes
│       ├── dependency_graph.json
│       ├── graph_analysis.json
│       ├── skipped_files.json          # optional on older indexes
│       ├── git_commits.json            # optional: absent without readable git history
│       ├── SUMMARY.md
│       ├── models/
│       │   ├── _index.json
│       │   └── <unit filename>.json
│       └── flows/
│           ├── flow_index.json
│           ├── by_unit.json             # optional inverted flow membership
│           ├── top_level_constants.json # optional top-level constant verdicts
│           └── <flow filename>.json
├── woods.json                 # optional configuration artifact
├── dumps/                     # optional semantic-store snapshots
└── ...                        # operational state and locks
```

The configured root can differ between a container and the host. Resolve the
relative payload against the root visible to the reader, not the writer's path.

`generation.json` is one JSON object, for example:

```json
{"number":42,"token":"978e69b524ac74fa","updated_at":"2026-09-15T12:00:00Z","reason":"incremental","payload":"payloads/gen-42"}
```

| Field | Contract |
|---|---|
| `number` | Positive integer, incremented on publication. It is local to this index; deleting/recreating the index can restart it. |
| `token` | Opaque string, changed on each publication. Compare it as well as `number`; do not depend on its length or encoding. |
| `updated_at` | ISO8601 publication timestamp, distinct from source modification times. |
| `reason` | String or null describing the publication, such as `full`, `incremental`, or `refresh`. Treat values as extensible. |
| `payload` | Relative directory name for this generation. Current writers use `payloads/gen-N`; follow the field instead of constructing it. Omitted/null means a flat layout. |

Reject an absolute payload path or one whose resolved real path escapes the index
root, including through a symlink.
The payload directory, once resolved, is the root for everything inside it: Woods refuses a symbolic link anywhere
below it, and a file there that is not a regular file, even when the link would stay inside the index root.
`dumps/` and the dump directory named by `dumps/latest` follow the same rule as the payload pointer.
Woods writes and removes below the index only through real directories; the payload and dump directories may also
be a link that stays inside the index root, as their reads allow.
These refusals cover symbolic links, files that are not regular files, and in-place writes (an append, a lock or
state file rewritten in place) to a hard-linked file; reading a hard-linked file is allowed, as seeded payloads share
their files with the previous generation, and a write that renames a new file into place never changes another name.
Replacing a path between the check and the use is out of scope.
Unknown fields can be ignored. A missing
pointer can mean an older flat index or no index at all; it is not evidence that a
payload directory is published. An existing malformed pointer or a missing named
payload is an error to investigate, not permission to silently serve root files.
Some gem readers have permissive flat fallback for these failures; the publication
gates below deliberately fail more strictly.

### Payload artifacts

Read JSON artifacts as UTF-8 regardless of the reader process's locale. Unit
identifiers, source code, paths, and metadata can contain non-ASCII characters.
Reject invalid UTF-8 rather than replacing bytes in published source evidence.

| Artifact | Presence and meaning |
|---|---|
| `manifest.json` | Required for a complete structural publication. Counts by extractor directory, totals, extraction timestamp and provenance. Optional fields vary by writer/version; see [writer provenance](PUBLISHED_INDEX.md#manifest-writer-provenance). |
| `source_inputs.json` | Versioned source-input identities and per-consumer provenance for this exact generation; old indexes may omit it. See [source freshness](SOURCE_FRESHNESS.md). |
| `source_references.json` | Internal, versioned candidate and edge-ownership cache for this generation. Included in Woods 2.1. Older indexes remain readable without it; supporting incremental writers may require a [full baseline rebuild](INCREMENTAL_EXTRACTION.md#source-reference-baseline-and-upgrades). Preserve it when copying payloads. `woods:validate` and `woods_status` report whether its absence or damage means [incremental readiness](INCREMENTAL_EXTRACTION.md#incremental-readiness) is lost; the index stays readable. Not a public query schema. |
| `dependency_graph.json` | Required for a complete structural publication. Typed graph data (`nodes`, `edges`, `reverse`, `reverse_via`, `type_index`, `file_map`, `pagerank`, and optional `namespace_files` mapping active `Foo::*` namespace names to pure `module Foo; end` files); an empty graph is valid. |
| `<type>/_index.json` and unit JSON | Present for extracted families. `_index.json` is an array of unit summaries; an empty array is valid. Disabled/unavailable families may be absent. Do not infer completeness from a fixed count of directories. |
| `graph_analysis.json` | Derived graph analysis when produced. Treat absence as unavailable analysis, not an empty or corrupt unit index. `unmodelled_tables` lists the `database_table` units no model reads. `domain_clusters` lists the clusters of `GraphAnalyzer#domain_clusters` seeded from `::` namespaces, Packwerk packages, and top-level resource families/central models (minimum size 3 for merged namespace clusters; models connect only through associations and other models so peripheral tooling namespaces do not absorb core models) over the application's own units: the types that carry a [container](EXTRACTOR_REFERENCE.md#container-attribution), with source inside the application. Framework sources, engines, tests, configuration and gem-defined models (`ActiveStorage::Blob`) take no part: `name`, `hub`, sorted `members`, `typed_members` (each `{ identifier, type }`, the type of the member's primary graph node), `member_count`, `entry_points`, at most 20 `boundary_edges` and `types` counts; `stats.domain_cluster_count` counts them. Full and incremental runs publish the same clusters for the same graph. `package_sizes` totals each Packwerk package over the distinct files its application units were read from (`files`, `lines`, `loc`, and `types`, `loc` by the unit type that sorts first for each file; see [Source size](EXTRACTOR_REFERENCE.md#source-size)); it is `{}` when no unit has a package. |
| `skipped_files.json` | Swept Ruby files and GraphQL operation documents (`config.graphql_document_paths`) that produced no unit: `total`, `counts` by reason, and `files` as `{ path, reason }` sorted by path. Ruby reasons are `rejected_by:<extractor>`, `parse_error`, `no_declaration`, `namespace_only`, `not_owned` and `template` (a generator template under `lib/`); document reasons are `graphql_unavailable`, `schema_definitions` and `parse_error`. A template file named by a sweep glob is listed with `non_view_template`, `unsupported_template_engine` or `rejected_by:view_templates`. With `precompute_flows = :best_effort`, `flow_failures` lists each action whose flow did not assemble as `{ entry_point, controller, action, reason: "flow_assembly_error", error }`, sorted by entry point and absent when there are none; `total` and `counts` still count files only. Written by full and incremental runs alike; older indexes may omit it. Informational, never a validation failure. |
| `git_commits.json` | Optional [commit table](#commit-table): HEAD-reachable commits in a bounded window that touched an indexed path, with their files, and a path => commits index. Absent when the writer had no readable git history or predates the table; absence is unknown history, not "no commits". |
| `flows/flow_index.json` and flow documents | Optional precomputed flows. Use the index's relative paths; do not invent flow filenames. |
| `flows/by_unit.json` | Optional inverted precomputed-flow membership, keyed by unit identifier, then unit type, with sorted unique entry-point arrays. See [inverted flow membership](#inverted-flow-membership). |
| `flows/top_level_constants.json` | Optional, written by flow precomputation: `{ "top_level_constants": [...] }`, the sorted short names of graph identifiers that the booted application already defined as top-level constants (`Object.const_defined?(name, false)`, never by autoloading). Flow assembly reads it to mark such a short-name call ambiguous (#967). Derived from the whole graph, so full and incremental runs publish the same list. Absent in older indexes; a reader then resolves as before. |
| `SUMMARY.md` | Generated human-readable summary, not a machine schema. |

Unit summaries identify units, but do not carry an artifact filename. Their
`file_path` names the application's source file, not the unit JSON file. To avoid
reimplementing filename normalization, scan JSON files in a needed type directory
(excluding `_index.json`) and match the JSON `identifier` **and** `type`. The same
identifier can exist in multiple types. The full unit fields are documented in
[Extractor reference](EXTRACTOR_REFERENCE.md#extractedunit-field-reference).

A unit's `dependents` array holds one entry per incoming edge:
`{ "identifier", "type", "via" }`, sorted by identifier, type, then `via`. The
same caller appears once for each edge kind that reaches the unit (for example
`type_reference` and `code_reference`), and `via` tells the rows apart. `via` is
`null` when the edge kind is unknown. Older indexes omit `via`; readers that
only use `identifier` and `type` keep working. Entries within one `_index.json`
are sorted by `identifier`, so repeat extractions of the same tree publish the
same bytes.

The graph's `nodes`, typed variants, forward/reverse relationships and relationship
metadata belong to the graph format; preserve them when transporting the index.
Extractor directories can contain multiple unit types: `graphql/` contains
`graphql_type`, `graphql_mutation`, `graphql_resolver`, and `graphql_query`, while
`rails_source/` contains `rails_source` and `gem_source`, and `routes/` contains
`route` and `route_file`. Validate and retain the
artifact's actual type instead of deriving it by singularizing the directory.
A directory name is not a type filter: only `graphql` and `rails_source` are
family aliases that select a whole directory, and `route` selects `route`
units only.

Do not flatten typed variants into a single node per textual identifier. The
static Woods self-map has the same publication envelope but different type
families and `manifest.provenance.mode`; it is not Rails runtime evidence.

### Action-specific route dispatch (`target_member`)

In `dependency_graph.json`, `route_dispatch` edges may carry additive `target_member` metadata.
Forward records in `edges` and `variants` place it beside `target` and `via`:

```json
{
  "target": "PostsController",
  "via": "route_dispatch",
  "target_member": {
    "kind": "action",
    "name": "index",
    "resolution": "resolved",
    "owner": "PostsController",
    "defined_in": "PostsController",
    "file": "app/controllers/posts_controller.rb",
    "line": 6,
    "column": 2
  }
}
```

In `reverse_via`, the target is the bucket key, not a field on each record.
Each reverse record identifies the caller with `source` and `source_type`:

```json
{
  "reverse_via": {
    "PostsController": [
      {
        "source": "GET /posts",
        "source_type": "route",
        "via": "route_dispatch",
        "target_member": { "kind": "action", "name": "index", "resolution": "resolved" }
      }
    ]
  }
}
```

- Unit endpoints retain the controller identifier, `type: "controller"`, and `via: "route_dispatch"`.
  Graph reach, PageRank, and shortest-path selection are unchanged; no method units are invented.
- `resolution` is `resolved`, `inherited_gem_action`, `implicit_render`, or `dynamic_action`.
  It can also be `missing_action`, `unresolved_controller`, or `unresolved`.
- Definition evidence (`owner`, `defined_in`, `file`, `line`, `column`) comes from the generation's `:controller` node.
  It uses `action_sources` and `inherited_gem_action_owners`, preserving inherited and concern-defined owners.
  Route units do not cache stale owner facts.
- Non-controller endpoints (`mount`, `redirect`, `rack_endpoint`) never carry `route_dispatch` or `target_member`.
- Readers preserve `target_member` when present and accept older indexes without it.
  These include `PublishedIndex#edges`, `TraversalEvidence`, `ShortestPath`, and MCP `path`.
- In Markdown and Obsidian route notes, **Depends on** shows the action name plus any recorded resolution and owner.
  For the full `target_member` record, including any source location, read `_woods/dependency_graph.json`.
- Adopting this feature on a pre-feature published index requires a full `woods:extract`.
  Readiness and build fingerprints do not force a rebuild.
  Controller-only incremental extraction carries unchanged pre-feature route edges without backfilling `target_member`.
- On legacy `route_dispatch` edges, absent `target_member` means evidence was **not captured** by the writer.
  It never means `missing_action` or that the route has no action.

### Constant-reference spans

The development writer's bounded #751 addition publishes `metadata.references`
in unit JSON separately from deduplicated graph edges:

```json
{"line": 8, "column": 4, "length": 6, "target": "Target", "target_type": "service", "kind": "constant", "confidence": "verified"}
```

The array preserves repeated reads and uses the actual typed registry target.
Line numbers are 1-based in that unit's published `source_code`; columns are
0-based UTF-8 byte offsets from the line start, and length is a byte count
(including original newlines for a multiline qualified constant). Do not use
character or UTF-16 string offsets to slice spans. A span in the unit's own
file also carries `file_line`, the line in that file; otherwise use
`source_line_map` to translate annotated lines to the primary source, or
validated `source_contributors` ranges for a composite library unit. Generated lines and
unproven source placement have no spans. An empty array reports no admitted,
placeable occurrences in this bounded pass; older indexes may omit the field.
It does not prove complete call coverage or method-level reachability.

The bounded #756 addition optionally attaches the immediate syntactic selector
to an admitted constant receiver:

```json
{"line": 8, "column": 4, "length": 20, "target": "NotifySubscribersJob", "target_type": "job", "kind": "constant", "confidence": "verified", "method": "perform_later"}
```

Coordinates still cover only the original constant, including any qualification
or root prefix. `method` is a UTF-8 string of 1–4096 bytes without control
characters. Operators, punctuation and Unicode names are supported. Both parser
backends apply the same bound; an unsupported selector is omitted while its
admitted constant span remains. Bare reads and argument constants also omit the
key, rather than using `null` or an empty string. Readers must accept mixed
seven- and eight-key records and older indexes without selector evidence.

Singleton parentheses are transparent: `(Target).call`, `Target.()`,
`Target&.call` and `Target::call` record `call`. Simple setters and indexing
record selectors such as `value=`, `[]` and `[]=`, and unary operators retain
their AST names such as `-@`. Compound writes (`Target.value += 1`,
`Target[index] ||= value`, and their other operator/boolean forms) omit a
selector on that receiver: one string cannot represent both getter and setter.
Nested calls in their arguments remain independent occurrences. Multi-expression
groups are not transparent receivers.

Rescue and `for` assignment targets, including nested destructuring targets,
also retain their admitted constant spans without a selector. Calls within their
receivers or index arguments retain their own immediate selectors. Ordinary
explicit setters remain annotated. An absent `method` means selector evidence
is unavailable in this bounded pass; it does not prove that the occurrence
cannot dispatch a call.

`verified` describes typed constant resolution, not method existence, visibility,
execution, dispatch or definition owner. For `Target.new.call`, the constant's
selector is `new`; for `Target.send(:call)`, it is `send`. Inherited job APIs and
framework-mediated mailer dispatch do not establish a method-definition owner.
This field adds no method table, excerpt, anchor or method-scoped reverse impact.

The Index Server's edge evidence (`path`, `explain: true`; Woods 2.2) uses the same three words for edges, with a
wider `verified`: source text resolved against live runtime tables.
Every edge a `verified` span adds is `verified` there, and so are route-helper, component and schema resolutions
that are not spans.
See [edge evidence](MCP_SERVERS.md#edge-evidence).

Static, ambiguous and declaration spans share the array (#751):

```json
{"line": 3, "column": 4, "length": 9, "target": "RefTarget", "target_type": "poro", "kind": "constant", "confidence": "static"}
{"line": 5, "column": 6, "length": 8, "kind": "constant", "confidence": "ambiguous", "candidates": [{"target": "Admin::Notifier", "target_type": "service"}, {"target": "Notifier", "target_type": "lib"}]}
{"line": 9, "column": 13, "length": 7, "target": "Author", "target_type": "model", "kind": "association", "confidence": "verified"}
{"line": 11, "column": 14, "length": 9, "target": "Post", "target_type": "model", "kind": "callback_method", "confidence": "verified", "method": "set_slug"}
```

- An `ambiguous` record has `candidates`, sorted by target and type, and no
  `target` or `target_type`. Never pick one silently.
- `static` means the literal spelling names exactly one indexed unit while the
  runtime lookup did not verify it.
  A `static` span is not an edge; a `static` [edge](MCP_SERVERS.md#edge-evidence) is a published edge found by a
  source-text match.
- Neither adds a graph edge.
- `kind` values are `constant`, `association`, `callback_method` and `scope`.
  Readers must ignore kinds they do not know.
- Records at the same position sort after the established constant order by
  kind and confidence.

`metadata.methods` (#752) lists method definitions in the same published
coordinates:

```json
{"name": "set_slug", "kind": "instance", "line": 41, "end_line": 43, "file_line": 36, "file_end_line": 38, "visibility": "private", "owner": "Post"}
```

**Two line systems.** `line`/`end_line` count lines of the unit's published
`source_code`, which carries Woods' headers and inlined concern blocks.
`file_line`/`file_end_line` are the lines in the file a reader opens: the
unit's own file, translated through `source_line_map`. Cite `file_line` when
pointing at code. `file_line` is null when the line has no mapped file line:
a line Woods added, code from a library unit's secondary contributor file
(`source_contributors` locates it), or any line of a unit whose placement in its
file was not proven (a slice of the file, or a file that could not be read).
The Markdown and Claude renderers of `lookup` print these entries as
`file lines: 36-38` first and `published source lines: 41-43` after, with
`in <concern>` when `file_unit` is set and `file line: not mapped` when
`file_line` is null. Entries without a `file_line` key (an index written
before these fields, or a reference span in another file) still print `line`.

A concern's methods inlined as a commented display block keep the concern as
`owner`, with `line` inside the block. Their `file_line` is the line in the
concern's own file, and `file_unit` names that concern's unit; resolve its
`file_path` to open it. `file_unit` is absent for the unit's own definitions.
An index written before these fields has only `line`/`end_line`. Absence of the key means the table is
unavailable (an older writer, or source that does not parse); an empty array
means no literal definitions.

A model callback entry can carry `declaration` (#817), the range of the single
call that declares it, in the same coordinates:

```json
{"type": "before_save", "filter": "set_slug", "kind": "before", "conditions": {}, "declaration": {"line": 8, "end_line": 8, "file_line": 3, "file_end_line": 3}}
```

`declaration` carries the same two line systems and, inside an inlined
concern block, the same `file_unit`.

Absence means the declaration is not a single literal-symbol macro call (a
proc, a framework callback, metaprogramming, two declaring calls) or the writer
predates the field. Controller filter entries carry the same `declaration`
(#820) beside their file-relative `line` and `file`, for filters this unit's own
source declares.

A verified span for a module mixed in carries `mixin` (#871), set to the
receiverless call that mixed it in:

```json
{"line": 3, "column": 10, "length": 6, "target": "Auditable", "target_type": "concern", "kind": "constant", "confidence": "verified", "mixin": "include"}
```

- `mixin` is `include`, `extend` or `prepend`. `kind` stays `constant`, so a
  reader that filters on `kind: constant` and `confidence: verified` still
  receives these spans. Use `mixin` to tell a module inclusion from a call.
- It tags a constant written directly as an argument: `include A, B::C`,
  `extend ::D`, `prepend(E)`. Each constant of a multi-argument call is tagged.
- It also tags the call inside an `included do` or `class << self` block and
  inside a method body. Any receiverless `include`, `extend` or `prepend` counts.
- Not tagged: a call with a receiver (`Other.include X`, `self.include X`,
  `singleton_class.prepend X`), and a constant that is only part of an argument
  expression (`include Wrapper.new`). Those keep their ordinary span.
- Only `verified` spans carry it. `static` and `ambiguous` spans do not.
- The key is absent on every other span, never `null`. Readers must ignore it
  when they do not know it, and accept older indexes without it.
- Like `method`, it records syntax. It does not prove that the module exists at
  runtime or that the call ran.

The generation-local internal reference cache is format 10 for this writer; Woods 2.1 wrote format 3.
An incremental write or targeted refresh refuses format 9 and earlier and asks for one full `woods:extract`
when the index holds a model, controller, service or other class-based unit whose Ruby file is under `app/` or `lib/`.
An index without such a unit runs on with an empty cache baseline.
Readers may continue to serve their original generation throughout a refused
upgrade. Copy the complete selected payload, including its reference cache.
See [extractor coverage](EXTRACTOR_REFERENCE.md#constant-source-references)
and [baseline upgrades](INCREMENTAL_EXTRACTION.md#source-reference-baseline-and-upgrades).
Qualification used the complete tracked synthetic `apps/rails-8.0-large` corpus
at woods-testbed `743a755dc88e87cf6c9d71562cbd144188d55974`, with the smoke dataset,
seed `20260914` and reference time `2026-09-14T12:00:00Z`. Fresh full extractions
compared Woods baseline `d5e3cb43bc9c9e442229fb942b6df533293797f6` with reviewed
candidate `6a023b02e5cd2327bff060ebe17eb04cb928bae7` under Ruby 3.3.1, Bundler
2.5.11 and Rails 8.0.5.1 (`aarch64-linux`), with identical non-Woods dependencies.

Both corrected extraction children and the comparison passed: all 449 typed
units had identical source paths, hashes and bytes; 111 verified spans across
40 units passed validation. Complete serialized unit JSON, including empty
reference arrays, grew from 2,826,201 to 2,859,614 bytes (+33,413, **1.182258%**),
below #751's approximately 15% decision threshold on this corpus. The private
reference cache was counted separately: 76,791 to 82,048 bytes (+5,257,
6.845854%). Total active payload grew from 3,470,098 to 3,508,760 bytes (+38,662,
1.114147%); all raw byte categories reconciled without normalization or
subtraction. Keys, other generations, logs, database and bundle were excluded.
No sidecar format is introduced.

An earlier comparison using different Woods mount paths failed the middleware
source-equality gate and was not a pass. The corrected pair staged both exact
snapshots sequentially at the same physical gem path in fresh processes,
retaining the strict equality gate. The earlier differing source text was not
retained, so mount-path confounding remains an inference for that failed run.
Separate validation passed 273 focused examples and two booted source-reference
equivalence examples; no local full suite or broad backend matrix was run. These
checks qualify the measured payload-size decision on this exact corpus and
provide the listed focused/booted evidence. Companion source and installed-artifact
transition acceptance is a separate gate; ordinary CI does not execute it. They
do not complete #751, qualify the later #756 selector addition, establish
method-level reverse impact or qualify a whole release.

### Commit table

`git_commits.json` lists every HEAD-reachable commit inside the window that
touched at least one indexed path (an application-owned `file_path` or
`source_paths` entry of a unit in this generation's graph), newest first in
`git log` order. It is optional: no file is written for an application without
readable history (no `.git` at the root, git missing, a shallow clone, a linked
worktree whose git directory is not reachable) or when the walk fails. An empty
`commits` array means readable history with nothing in the window.

```json
{
  "schema_version": 1,
  "head": "361468d0c3...",
  "since": "2025-10-23",
  "window_days": 365,
  "max_commits": 5000,
  "max_files_per_commit": 100,
  "line_stats": true,
  "hunk_budget": 50000,
  "indexed_paths_sha256": "9f2c...",
  "truncated": false,
  "commits": [
    {
      "sha": "361468d0c3...",
      "parents": ["2e8d0b4a17..."],
      "author": "Leah Armstrong",
      "date": "2026-10-20T14:02:11+02:00",
      "message": "Touch the author when a post is saved",
      "description": "Authors expect their profile's updated_at to move when they publish.",
      "files": [
        { "path": "app/models/post.rb", "status": "modified", "additions": 6, "deletions": 1,
          "hunks": [{ "old": [38, 1], "new": [38, 6] }], "hunks_truncated": false },
        { "path": "spec/models/post_spec.rb", "status": "added", "additions": 14, "deletions": 0,
          "hunks": [{ "old": [0, 0], "new": [1, 14] }], "hunks_truncated": false }
      ],
      "files_omitted": 0
    }
  ],
  "paths": {
    "app/models/post.rb": ["361468d0c3...", "2e8d0b4a17..."]
  }
}
```

| Field | Contract |
|---|---|
| `schema_version` | `1`. A reader must refuse another value rather than guess. |
| `head` | The full HEAD sha the walk started from; matches the manifest's `git_sha` for the same run. |
| `since`, `window_days` | The window: commits whose committer date is on or after `since` (UTC midnight), `window_days` before the run's UTC date. |
| `max_commits`, `truncated` | The commit bound (`config.git_commit_table_limit`); `truncated: true` when older commits inside the window were dropped by it. |
| `max_files_per_commit` | The per-commit file bound (`config.git_commit_table_files_limit`). |
| `line_stats`, `hunk_budget` | Whether files carry line counts and hunks (`config.git_commit_table_line_stats`, default true) and the table-wide hunk bound (`config.git_commit_table_hunk_budget`, default 50000). Both are part of what decides the table's content. |
| `indexed_paths_sha256` | SHA-256 of the sorted, newline-joined indexed paths the table was built for. |
| `history_rewrites` | The replace-ref and graft state the walk honoured: `none` for a plain history; a SHA-256 of the replace refs with their base (when replacement is on: `GIT_NO_REPLACE_OBJECTS` unset, `core.useReplaceRefs` not false) and the `info/grafts` file when either exists; `unknown` when git could not report them, or when they changed while the table was walked. Replace refs are read as git reads them: any ref below `GIT_REPLACE_REF_BASE` taken as a string prefix (`refs/replace/` when the variable is absent; set but empty means every ref) whose last path component is an object id. The grafts file is the one `GIT_GRAFT_FILE` or `info/grafts` names. A shallow repository has no table. With `head`, `since`, the bounds and `indexed_paths_sha256` it decides the content: any run, full or incremental, that finds them all unchanged keeps the file, and otherwise rebuilds it whole. A table marked `unknown`, and a table written before this field existed, is never kept, so the first run after upgrading walks history once. After that a normal `woods:extract` does not walk history again; a clean extraction (`woods:clean` first, or a fresh output directory) does. |
| `commits[].sha`, `parents` | Full object names. A merge lists every parent; its `files` are its diff against the first parent, as for `metadata.git`. |
| `commits[].author`, `date` | The author name as git records it (no email) and the committer date, ISO 8601 with offset. |
| `commits[].message`, `description` | The subject line, and the rest of the message trimmed (`""` when there is none). |
| `commits[].files`, `files_omitted` | Every path the commit touched inside the application root, indexed or not, application-relative, in git's order, with `status` `added`, `modified`, `deleted` or `type_changed`; renames appear as a deletion and an addition. At most `max_files_per_commit` are listed; the rest, and any path that is not valid UTF-8, are counted in `files_omitted`. |
| `commits[].files[].additions`, `deletions`, `hunks`, `hunks_truncated` | When `line_stats` is true: added and removed lines (null for a binary file or one the patch walk did not report), and the hunks as `[{old: [start, length], new: [start, length]}]` in the commit's own coordinates against its first parent (git `-U0`; an empty side starts at the line before). At most 100 hunks per file and `hunk_budget` across the table, newest commits first; a file cut by either says `hunks_truncated: true` and keeps its counts. Hunks are not mapped onto the current file. |
| `paths` | Each indexed path that has a commit in the table, sorted, to its commits' shas, newest first. Never bounded by `max_files_per_commit`, so co-change is complete: the commits of one path and the other `paths` entries that list the same shas. |

The walk is the one per-unit `metadata.git` uses: HEAD only (no unmerged branches
or remote refs), rooted at the application with `git -C`, honouring
`WOODS_GIT_DIR`, and mapping a nested application's paths out of a monorepo.
`metadata.git` counts a rolling 365 days; the table's window starts at a UTC
day boundary, so near the boundary the two can differ by up to a day.

### Test examples

A `test_mapping` unit publishes `metadata.examples` (#870): the groups and
examples of its file, read by static parsing of the published `source_code`.
No test runs and no framework loads. Lines are 1-based in the same published
coordinates as `metadata.methods`, with `file_line`/`file_end_line` beside them.

```json
{"kind": "example", "name": "returns the name", "label": "User#name returns the name", "chain": ["User", "#name"], "line": 3, "end_line": 5}
{"kind": "example", "name": null, "chain": ["User"], "line": 12, "end_line": 12, "dynamic": true}
{"kind": "example", "name": "works", "chain": ["Widget"], "line": 4, "end_line": 4, "generated": true, "skip": true}
```

| Key | Meaning |
|---|---|
| `kind` | `group` (`describe`, `context`, `feature`, a Minitest class), `example` (`it`, `specify`, `scenario`, `its`, `test "..."`, `def test_...`), `shared_group` (`shared_examples`, `shared_context`) or `include` (`it_behaves_like`, `include_examples`, `include_context`) |
| `name` | This node's own label, or `null` when the source does not state it |
| `chain` | The labels of the enclosing groups, outermost first (`null` for an unstated one) |
| `label` | The full description RSpec builds from `chain` and `name`. Absent when any part is `null`, for `include` entries and for anything inside a shared group |
| `line`, `end_line` | The node's extent, from its first call line to its closing `end` |
| `via` | On `include` entries, the call that includes the shared group |

The entries are in source order, a group before the nodes inside it. The
optional keys below are present only when true and absent otherwise, never
`false`:

- `dynamic`: the label is not fully known. `name` or a `chain` entry is `null`
  because the argument is interpolated, a variable or a call, or is missing
  (`it { ... }`, whose description RSpec derives at run time). The text is not
  guessed.
- `generated`: the node sits inside a block of an ordinary call, such as
  `%w[a b].each { ... }`, so the file does not say how many examples it makes.
  Its `name` can still be static.
- `shared`: the node is a shared group or sits inside one. Its examples run
  under whichever group includes it, in another file or the same one. This
  field adds no cross-file expansion.
- `focus`, `skip`, `pending`: written on the node (`fit`, `xit`, `xdescribe`,
  `:focus`, `skip: "reason"`, `pending: true`) or inherited from an enclosing
  group. `skip: false` and `focus: false` clear it. An example without a block
  is `pending`. Calls made inside an example body (`skip "later"`) are not read.

Limits:

- Static only. A symbol after the first argument is metadata, not label text.
  Labels from `let`, constants resolved at run time, custom `described_class`
  rules and metaprogrammed definitions (`define_method`, `class_eval`) are not
  followed.
- A Minitest class is a group only when it holds an example. `test "..."` and
  `def test_...` are read in Minitest files only; the spec DSL is read in both.
- `test_count` stays a separate, regex-based count and can differ from the
  number of `example` entries: it does not count `its`, `skip` or `pending`
  definitions and counts an example written once inside an iteration once.
- Absence of the key means the table is unavailable (source that does not
  parse), never "no examples"; an empty array reports none. Older indexes omit it.

### Inverted flow membership

When flows are precomputed, `flows/by_unit.json` is published alongside
`flow_index.json` in the same generation payload. For example:

```json
{
  "OrdersController": {"controller": ["OrdersController#create"]},
  "Shared": {
    "model": ["OrdersController#create"],
    "service": ["OrdersController#create", "OrdersController#show"]
  }
}
```

The two `Shared` entries represent distinct typed units. Look up both the
identifier and type; do not flatten the types. A controller step such as
`OrdersController#create` contributes the unit identity `OrdersController`
with type `controller`. Values are entry-point keys in `flow_index.json`,
not filenames. Keys are sorted recursively and arrays are sorted and deduplicated.
An empty object is a valid index with no expanded flow steps.

Membership means that a typed step was expanded in that flow document, within
its assembly depth limit. Unexpanded operation targets and cycle sentinels
are excluded. This is bounded flow evidence, not proof of every possible runtime
path or a method-level impact report.

Incremental publication replaces memberships for reassembled controllers,
removes deleted controllers' entries, and carries untouched memberships forward.
Older generations can contain flow documents without this inverse. On the next
flow delta, Woods reconstructs retained memberships from those documents; it
aborts publication if the required documents or a present inverse are unreadable
or malformed. A no-op can leave the older generation unchanged.

The artifact is optional: older writers and indexes without precomputed flows
may omit it. Absence means the lookup is unavailable, not that no entry point
touches a unit. Consumers can derive the same mapping from typed steps in the
selected generation's flow documents, or assemble flows on demand where that
capability is available. Do not mix documents from different generations.
Ruby readers use `Woods::PublishedIndex#flow_entry_points(identifier, type:)`
and `#flow_document(entry_point)`, which return `nil` when the artifact is absent.

### Semantic graph validation

`woods:validate` checks raw graph data against the unit indexes and artifacts in
one pinned published generation. This validation is included in Woods `2.0.0`.
It checks the shapes of `nodes`, `edges`, `reverse`, `file_map`,
`type_index`, and optional `variants`; typed identities must be unique and agree
with the actual indexed units. Forward sources must exist. Reverse, file, and
type memberships must match the union of primary and variant contributions.
When present, `reverse_via` must preserve the typed forward records and their
relationship attributes, including duplicate-record multiplicity.

Cycles, recursion, shared paths, cross-type identifier collisions, nil file paths,
and legacy bare-string edges are valid. Absent optional legacy fields remain
legal. A target absent from the nodes is an unresolved reference, not automatically
corruption: current metadata cannot distinguish an intentional external target
from an internal node and unit that are both missing. Validation cannot certify a
unique target type when several types share its name. A missing node whose typed
unit remains indexed is detectable and is an error.

The checker does not repair data, rerun extraction, or become a publication gate.
It reports identity/path diagnostics through the existing validation report and
nonzero task exit. It also supports the Woods static source map's explicitly
recorded type families; that does not give the map Rails runtime fidelity.
See [running validation from Ruby](PUBLISHED_INDEX.md#validate-a-published-generation)
and [semantic error recovery](TROUBLESHOOTING.md#semantic-graph-validation-errors).

### File profiles and file membership

`file_map[path]` lists units associated with a source file, including whole-file
profiles. It does not promise that every identifier names a Ruby constant. A
node with `source_paths` (a library unit assembled from several files, or a rake
task defined or enhanced in several files) is mapped from every listed path
instead of its `file_path`, and validation expects exactly those paths. New
writers mark graph nodes of types `caching`, `configuration`, `test_mapping`,
`rails_source`, and `gem_source` with `"kind": "file_profile"`. The same field
appears on non-primary typed variants.

For example, `app/controllers/things_controller.rb` can map to both
`ThingsController` and a caching unit named `app/controllers/things_controller.rb`.
Inspect each typed node's `kind` to distinguish the profile; both retain their
file membership so a source edit refreshes both units. Do not classify units by
comparing the identifier with the path, and do not interpret a missing `kind` as
proof that the unit names a constant.

Older indexes omit the marker. Woods derives it from these known extractor types
when loading and republishing a graph, including unchanged incremental nodes.
Raw consumers of older indexes must treat absent markers as unclassified or use
the documented type list. Identifiers, `file_map`, and type membership retain
their existing shapes; older readers can ignore `kind`.

Multi-source library nodes carry `git_sources`, the number of contributors
with Git facts. Zero means the contributors were counted but none had facts;
an absent field in an older graph is unknown. Incremental publication backfills
this count from retained unit JSON without refreshing or re-dating those facts.
Unreadable unit metadata is retried on a later publication rather than assigned
a verified zero.
The manifest counts the library once when `git_sources` is positive; see
[Git trust diagnostics](TROUBLESHOOTING.md#checking-whether-git-facts-can-be-trusted).

### Node summaries: unresolved renders and action facts

New writers summarise two per-unit facts on each graph node, primary and
variant alike, so a reader can find the units that have something to report
without opening every unit (#837):

- `unresolved_render_count`: how many entries the unit's
  `metadata.unresolved_renders` lists; omitted when there are none.
- `fact_actions`: the sorted actions the unit's `metadata.action_facts`
  covers (controllers and mailers); omitted when the unit publishes no
  action facts.

```json
{
  "nodes": {
    "WidgetsController": { "type": "controller", "unresolved_render_count": 2, "fact_actions": ["index", "show"] }
  },
  "node_facts": ["fact_actions", "unresolved_render_count"]
}
```

`node_facts` names the summaries the writer publishes, so a reader can tell
"no unit has one" from "this writer does not summarise it". Both values are
derived from the unit's own metadata when it registers, by the full and the
incremental writer alike. `PublishedIndex#units_with` reads them.

### Reverse relationship records

New writers add `reverse_via` to `dependency_graph.json`. Each target identifier
maps to its incoming relationship records, including the owning source type:

```json
{
  "reverse": { "Gadget": ["Widget"] },
  "reverse_via": {
    "Gadget": [{ "source": "Widget", "source_type": "service", "via": "render" }]
  }
}
```

The existing `reverse` arrays retain their bare identifiers. `reverse_via` includes
edges from primary nodes and typed variants; several records can share a source
and target while differing in type, relationship, or association attributes.
Optional `through`, `through_db`, and `disable_joins` values match the forward
edge. On an association edge `through` is the through association; on a
`job_enqueue`, mailer or service edge it is the sorted, comma-joined list of
the public methods that reach the target (see "Method side effects" in
[EXTRACTOR_REFERENCE.md](EXTRACTOR_REFERENCE.md)). A `null` relationship means
unknown legacy evidence. Target type remains
unresolved when the target identifier belongs to multiple types; the source type
does not resolve that ambiguity.

These are recorded dependencies, not proof that changing a target breaks every
source. For example, `factory_for` and migration `reference` edges describe
different relationships from a runtime `render` edge. Consumers can inspect one
target bucket without scanning the whole forward graph. Buckets and records are
deterministically ordered, but consumers should treat the ordering as incidental.

Older graphs omit `reverse_via`; absence means relationship detail must be derived
from forward edges and variants, not that there are no dependents. Woods rebuilds
this derived index from forward evidence when loading and republishing a graph.
Existing readers can ignore the additive field; a subsequent changed extraction
or full run publishes it. A no-op leaves the previous generation unchanged.

### What is outside this structural snapshot

`woods.json`, `dumps/`, embedding checkpoints, temporal snapshots, watch status,
pending paths, MCP task records, exporter state and extraction/startup lock files
have separate lifecycles. Their presence is configuration-dependent. Do not glob
them into a structural payload or assume `generation.json` commits them together.
A semantic/MCP deployment also needs its configured stores and artifacts; copying
a structural payload alone does not clone that deployment.

`<output>/.source-inputs.key` is private operational state used to verify source
identities. Never include it in a published/exported structural snapshot; without
it, a recipient can still read the index but source freshness is unknown.

Temporary filenames, abandoned payloads, lock sidecars, retained-directory counts,
and summary formatting are implementation details. Never remove or modify locks
to make a reader proceed.

## Atomic publication is not indefinite retention

For a payload publication, Woods writes the payload, flushes it, and atomically
replaces `generation.json` last. Capturing that pointer once selects a complete,
immutable structural generation. Opening each file through a freshly reread pointer
can mix generations and defeats that guarantee. A failed/no-op run does not advance
the pointer. [Durability details](PUBLISHED_INDEX.md#durability-the-pointer-is-the-commit-point)
explain the flush boundary.

Retention can delete an older payload after the reader selects it. The default
retains three generations, not three minutes. To keep a multi-file read or copy
safe from Woods retention:

1. Read and validate the pointer; resolve its payload inside the root.
2. Open that payload's existing `manifest.json` **read-only** and take a shared
   advisory `flock` on that open file. Do not create a new lock file.
3. Re-read the pointer and confirm it is unchanged; verify the pathname still
   names the open manifest inode. A pruner may have won between steps 1 and 2.
4. Keep the handle/lock open for **all** reads or the complete copy. Use the single
   captured payload path throughout. Once pinned, a later pointer advance is fine.
5. Close the handle when done. On a race, discard partial results and retry the
   entire operation from step 1, with a bounded retry count.

Woods retention attempts a nonblocking **exclusive** `flock` on that same manifest
before deletion and skips a payload held by readers. These are advisory filesystem
locks, not Woods' writer-coordination locks. Ordinary readers need no exclusive
lock and need not take `extraction.lock` or its guard. A lock-free reader must
accept disappearance and restart the whole read; it must never silently replace
missing files with files from another generation.

This protocol protects against cooperating retention only. It does not protect
against `woods:clean`, manual deletion, index replacement, or a filesystem that
does not coordinate `flock` across its clients. Stop writers/cleanup and read an
immutable snapshot if that protection is unavailable. Flat indexes (including
the opt-in `WOODS_ALLOW_FLAT_FALLBACK=1` full-extraction fallback) have
individually replaced files, not multi-file atomicity; read/copy them only with
writers stopped.

### Writer stages and lock takeover

Each run builds its payload in a private stage, `payloads/.stage-<n>-<token>-<run>`,
named with the token of the writer lock it holds and a part unique to the run.
Two runs in one process that hold the same lock therefore never share a stage.
A stage is not a generation: readers, pins and retention only consider `gen-<n>`.
Ignore stages, and never read or copy one.

Moving the stage to `gen-<n>`, replacing `generation.json` and retention all run
while the writer proves it still owns `extraction.lock`, under the same guard
(`.extraction.lock.guard`) a takeover takes. A writer that paused past its lease
(a laptop sleeping mid-run) and was taken over finds the lock is no longer its
own when it reaches that step. It then stops without renaming, publishing or
pruning anything, removes its own stage, and reports `Could not publish
generation … no longer held by this writer`. The successor's generation and every
pinned reader are unaffected.

A direct `Extractor#refresh`, `#extract_changed` or `#extract_all` call holds no
lock while it builds its stage, and takes the lock only to publish. If another
writer published while it ran, its stage was seeded from an older generation
and lacks that writer's changes, so it refuses with `generation moved to <n>
during publication (expected <m>)`, removes its stage, and leaves the newer
generation active. Run it again, or use the rake tasks, which hold the lock for
the whole run.

The same fence covers the snapshot store write after a full run's publish, and
each deletion `woods:clean` makes, so neither can touch a successor's state. The
lock is not supported on NFS; see
[writers serialize](WATCH_DAEMON.md#within-one-worktree-writers-serialize).

A run that publishes nothing (a no-op incremental run, a failed run) removes its
own stage. A stage left by a crashed writer is removed by a later lock holder
once it has been untouched for 24 hours.

### Payload directory failure

A full extraction that cannot create its payload directory (permissions, free
space, a broken mount) raises `Woods::ExtractionError`. The published generation
does not change, so readers keep serving the last good index. Earlier versions
warned and wrote the index flat into the output root, which replaces files one
at a time and is not atomic.

Set `WOODS_ALLOW_FLAT_FALLBACK=1` to restore the flat fallback. Woods then logs
a warning saying the publish is not atomic. Incremental runs and refreshes never
use the fallback over a payload-born index, with or without the flag. Existing
flat indexes stay readable.

### Persistent retention pins

Current source adds `woods:pin[N]` and `woods:unpin[N]` for a review base that
must survive several extractions and reader restarts. Check that the installed
Woods version includes these tasks before using them. `N` is the positive
`generation.json.number` of this index, not a Git SHA, snapshot ID, pointer token,
or payload path. Capture it before extracting the review head:

```bash
WOODS_OUTPUT=tmp/woods bin/rails 'woods:pin[42]'
WOODS_OUTPUT=tmp/woods bin/rails woods:stats
# Save the review result, then release the base:
WOODS_OUTPUT=tmp/woods bin/rails 'woods:unpin[42]'
```

The Ruby equivalent is `Woods::PayloadStore.new(output_dir).pin(42)` or
`.unpin(42)` after `require 'woods/payload_store'`. Each returns `true` when it
changes the pin set and `false` when already in the requested state. `.pins`
returns sorted integer generation numbers. Pins are a set, not reference counts:
coordinate shared ownership before unpinning a base another review still needs.

Pinning requires an existing retained `payloads/gen-N` directory at or below the
current published number, a valid atomic publication pointer, and JSON-object
manifest and graph artifacts. Missing, future, malformed, incomplete, symlinked,
and flat payloads are rejected. There is no historical publication ledger:
validation identifies retained payloads in the current index history; it cannot
certify manually restored directories. Generation numbers are local to the index
lifetime. Replacing/resetting its pointer or payload tree is outside this contract.
Woods refuses to reuse or rename over a pinned payload number during writer
recovery, preserving its bytes if the marker is lost. An existing pin can be
released even if external cleanup removed its payload.
An unpinned unknown generation is rejected rather than silently accepted.

Pins persist in `<output>/generation_pins.json`, a versioned operational JSON
object (`{"version":1,"generations":[42]}`), outside immutable payloads and
separate from temporal snapshot retention. Do not copy it into an exported
structural snapshot. Missing state means no persistent pins for older indexes;
unreadable/malformed state fails retention closed and is reported as an error.
Update pins through Woods rather than editing state or lock files directly.

Pin/unpin updates and pruning serialize on a stable advisory lock and state
updates use durable atomic replacement. If pruning wins the race and removes a
payload, pinning fails; a successful pin is visible before pruning can delete it.
Retention keeps pinned payloads **in addition to** the usual recent-generation
budget, logs each skipped persistent pin, and retries released payloads on the
next publication. `woods:stats` lists the persistent numbers, `woods_status`
reports them as `index.retention_pins`, and Ruby readers call
`Woods::PublishedIndex.retention_pins(output_dir)`. Status reports unreadable
state as `retention_pins: null` with `retention_pins_error`, never as an empty list. Releasing a pin
does not delete a payload immediately; an active reader's manifest lock still
protects it. Disk usage can grow until pins are released.

Persistent pins protect against cooperating Woods retention. `woods:clean`,
manual deletion, index replacement, and older Woods writers that do not understand
the registry remain outside that guarantee. Keep the manifest-lock read protocol
above for complete reads/copies, and coordinate cleanup and writer upgrades.

## Bash and jq: read one pinned generation

Requires Bash, jq, GNU `realpath`, util-linux `flock`, and Linux `/proc`. Save as
`read-woods.sh`, then run `bash read-woods.sh '/path with spaces/tmp/woods'`.
The final command reads manifest and graph under the same lock. Substitute other
reads or a complete copy **inside** the script before it exits. Printing a path
and consuming it after the script exits does not keep it pinned.

Exit 75 means a possible publication/retention race: retry the whole script a
bounded number of times (for example three), discarding any previous output.
Other nonzero exits need investigation. A persistent 75 can mean a broken index.

```bash
#!/usr/bin/env bash
set -euo pipefail
fail() { echo "$*" >&2; exit 1; }
retry() { echo "$*; retry the whole read" >&2; exit 75; }
root=$(realpath -e -- "${1:?provide the index root}")
[[ -d "$root" ]] || fail 'Index root is not a directory'
[[ -f "$root/generation.json" ]] || fail 'Missing pointer: legacy or unpublished index'
marker=$(cat -- "$root/generation.json") || retry 'Cannot read pointer'
jq -e '
  if type != "object" then false
  elif (.number | type) != "number" then false
  else (.number >= 1 and (.number | floor) == .number)
    and (.token | type == "string" and length > 0)
    and (.payload | type == "string" and length > 0)
    and (.payload | explode | all(. >= 32 and . != 127))
  end
' <<<"$marker" >/dev/null || fail 'Invalid pointer or flat layout'
relative=$(jq -r '.payload' <<<"$marker")
[[ "$relative" != /* ]] || fail 'Absolute payload path'
payload=$(realpath -e -- "$root/$relative") || retry 'Missing payload'
[[ -d "$payload" && "$payload" == "${root%/}/"* && "$payload" != "$root" ]] \
  || fail 'Payload must resolve inside the index root'
exec 9< "$payload/manifest.json" || retry 'Missing manifest'
flock -sn 9 || retry 'Cannot pin manifest'
current=$(cat -- "$root/generation.json") || retry 'Pointer disappeared'
[[ "$current" == "$marker" && "$payload/manifest.json" -ef /proc/self/fd/9 ]] \
  || retry 'Publication changed or retention removed the payload'
jq -n --argjson generation "$marker" \
  --slurpfile manifest "$payload/manifest.json" \
  --slurpfile graph "$payload/dependency_graph.json" \
  'if ($manifest | length) == 1 and ($manifest[0] | type) == "object"
      and ($graph | length) == 1 and ($graph[0] | type) == "object"
   then {generation: $generation, manifest: $manifest[0], dependency_graph: $graph[0]}
   else error("Manifest and graph must each contain exactly one JSON object") end'
# Descriptor 9 closes on exit, releasing the retention pin.
```

## Python: keep the pin while using the payload

Requires Python 3.9+ on Unix with working `fcntl.flock`. Save as `read_woods.py`
and run `python3 read_woods.py '/path with spaces/tmp/woods'`. The context manager
retries acquisition three times. Errors during the read/copy propagate: discard
partial output before retrying the entire operation. The scripts assume a trusted
Woods-owned index; path containment is not a sandbox for hostile filesystem changes.

```python
import contextlib
import fcntl
import json
import os
from pathlib import Path
import sys
import time


@contextlib.contextmanager
def pinned_payload(index_root):
    root = Path(index_root).resolve(strict=True)
    pointer = root / "generation.json"
    if not pointer.is_file():
        raise ValueError("Missing pointer: legacy or unpublished index")
    for attempt in range(3):
        handle = None
        try:
            raw = pointer.read_bytes()
            marker = json.loads(raw)
            if not isinstance(marker, dict):
                raise ValueError("Pointer must be an object")
            number, token, name = (marker.get(k) for k in ("number", "token", "payload"))
            if type(number) is not int or number < 1 or not isinstance(token, str) or not token:
                raise ValueError("Invalid generation identity")
            if not isinstance(name, str) or not name or Path(name).is_absolute():
                raise ValueError("Invalid payload path or flat layout")
            if any(ord(char) < 32 or ord(char) == 127 for char in name):
                raise ValueError("Control character in payload path")
            payload = (root / name).resolve(strict=True)
            if not payload.is_dir() or root not in payload.parents:
                raise ValueError("Payload must resolve inside the index root")
            manifest = payload / "manifest.json"
            handle = manifest.open("rb")
            fcntl.flock(handle, fcntl.LOCK_SH | fcntl.LOCK_NB)
            if pointer.read_bytes() != raw or not os.path.samestat(os.fstat(handle.fileno()), manifest.stat()):
                raise BlockingIOError("Publication changed or payload was removed")
        except (FileNotFoundError, BlockingIOError):
            if handle is not None:
                handle.close()
            if attempt == 2:
                raise
            time.sleep(0.05)
        except BaseException:
            if handle is not None:
                handle.close()
            raise
        else:
            break
    try:
        yield marker, payload
    finally:
        handle.close()


if __name__ == "__main__":
    with pinned_payload(sys.argv[1]) as (generation, payload):
        manifest = json.loads((payload / "manifest.json").read_text(encoding="utf-8"))
        graph = json.loads((payload / "dependency_graph.json").read_text(encoding="utf-8"))
        if not isinstance(manifest, dict) or not isinstance(graph, dict):
            raise ValueError("Manifest and graph must each contain exactly one JSON object")
        # Read more artifacts, or copy the whole payload, before leaving this block.
        print(json.dumps({"generation": generation, "manifest": manifest, "dependency_graph": graph}))
```

## Shipping a structural snapshot

While the pin is held, copy the selected payload into an unpublished staging
location. Preserve the payload's relative path and pair it with the **captured**
`generation.json`, not a later pointer reread from the live index. For example,
a captured `payloads/gen-42` must still resolve to that directory in the exported
root. Validate the copied manifest and graph, then publish the staged copy as a
whole, or upload its payload first and switch the destination pointer last.
Do not upload `generation.json` first or advertise a failed/partial copy.

The retention lock is local coordination; do not copy its file descriptor or
writer lock files. Copying `manifest.json` normally copies content, which is correct.
Objects in a destination store do not inherit the source's locking guarantees;
protect any later destination pruning with that destination's own reader protocol.

## Compatibility within Woods 2.x

[Compatibility](COMPATIBILITY.md#index-readers) says what an index reader can rely on within a major release,
and which changes a minor release makes only with an upgrade note.
