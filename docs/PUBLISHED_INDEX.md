# Reading a published index from Ruby

For shell, Python, shipping snapshots, or direct JSON access, use the
[published filesystem layout contract](INDEX_LAYOUT.md).

`Woods::PublishedIndex` is the stable, read-only API for tools that are not MCP clients: RuboCop cops, CI gate scripts, and the `woods:check:*` tasks. It needs no Rails, opens one published generation, and never moves off it for the life of the reader.
[Compatibility](COMPATIBILITY.md) says what that promises within a major release.

```ruby
require 'woods/published_index'

index = Woods::PublishedIndex.new(Rails.root.join('tmp/woods'))
index.generation_number            # => 42
index.unit('Order')                # => { "type" => "model", "identifier" => "Order", ... }
index.units(type: 'model')         # => index entries with a "type" key
index.edges(via: 'belongs_to')     # => [{ from: "Comment", to: "Post", via: "belongs_to", through: nil, through_db: nil, disable_joins: false }]
index.dependents_of('Post')        # => ["Comment", "PostsController"]
index.table_database_map           # => { "orders" => "primary", "events" => "analytics" }
index.external_dependency_checksum # => "9f2c81ad..." (changes on every publish)
index.close
```

Prefer the block form so the lock in the next section is always released:

```ruby
Woods::PublishedIndex.open(Rails.root.join('tmp/woods')) do |index|
  index.table_database_map
end
```

## Validate a published generation

```ruby
require 'woods/resilience/index_validator'

report = Woods::Resilience::IndexValidator.new(index_dir: 'tmp/woods').validate
report.valid? # false when artifact or semantic graph errors were found
report.errors
report.warnings
```

`woods:validate` uses the same checker. Supporting development versions validate
raw graph relationships as well as JSON, content hashes, and indexed files; see
the [semantic invariants and limits](INDEX_LAYOUT.md#semantic-graph-validation).
Errors retain typed identifiers and artifact paths. Writer-version and source-path
warnings keep their existing advisory behavior.

Each call resolves and pins one published generation for all checks. Concurrent
publication can advance the pointer, but retention cannot remove the payload
being validated. The next call sees the new generation. Locks release on success
and errors; malformed pointers fail instead of falling back to stale root files.
Legacy flat layouts remain supported but cannot provide immutable-generation
isolation against in-place writes. Bare type-directory fixtures without a
manifest retain structural-only validation.

The reusable `Woods::Resilience::GraphInvariantValidator` accepts raw string-keyed
`graph:` data and typed `index_entries:` and returns an array of errors without
modifying either input. Callers supplying raw data must keep it within one pinned
generation and verify the unit artifacts themselves, as `IndexValidator` does.
Validation is a read-only diagnostic, not automatic repair or proof of runtime
execution.

## Manifest writer provenance

The published `manifest.json` records `woods_version`, a string naming the Woods gem version
that last published that manifest. Full extraction, changed incremental runs,
targeted refreshes, and the static Woods self-map write it. A no-op leaves the
published manifest and its version unchanged. Resolve the manifest through the
generation pointer, as Woods readers do.

A version string cannot tell builds between two releases apart: every build
pinned to a git revision reports the same `x.y.z.alpha`. So the manifest also
records:

| Field | Value |
|---|---|
| `woods_revision` | Full git revision of the writing Woods build: the locked revision of a Bundler git source, or `git rev-parse HEAD` of a checkout whose root is the gem root (a path gem or development checkout). `null` for a released gem. A gem vendored inside another repository never reports that repository's revision. |
| `woods_revision_dirty` | `true` when that checkout had uncommitted changes under `lib/`, `exe/` or the gemspec; `false` for a clean checkout or a Bundler git source; `null` without a revision. |
| `root` | Absolute application root the run indexed. `woods:seed` rewrites it for the new worktree. |

They are manifest-only: no unit or payload digest includes them. Readers use
them for the [served index identity](MCP_SERVERS.md#served-index-identity):
which checkout an index describes, and whether the build reading it is the one
that wrote it.

Older manifests may omit `woods_version` or contain `null`; that means unknown.
`woods_status.index.woods_version` reports this value from the served manifest,
while `woods_status.server.version` identifies the running MCP reader. The reader
never substitutes its own version for missing writer provenance.

`woods:validate` warns when a present writer version is malformed or its major
version differs from the installed validator. The warning is advisory and does
not invalidate an otherwise structurally valid index. Re-run full extraction
when investigating a major-version mismatch. Matching versions do not certify
compatibility: an incremental publisher can retain units written by an older
version. This field does not replace the [upgrade procedure](UPGRADING_TO_2.md).

## Manifest extractor timings

A manifest written by Woods 2.2.0 or later may carry `extractor_timings`: the
wall seconds each extractor family spent during the run that published it,
keyed by extractor key (the `counts` keys), sorted by key, rounded to three
decimals.

```json
"extractor_timings": {
  "controllers": 2.013,
  "js_modules": 9.804,
  "models": 1.25,
  "view_templates": 12.418
}
```

A full extraction times every family it ran; an incremental run or a targeted
refresh (`woods:refresh`) records only the families it reached, per file or
wholesale, so the key describes that run's work, never the whole index. The key
is absent, not `{}`, when the run timed nothing, and older manifests omit it.
The timings are measured on the monotonic clock around each family's extractor
calls; they exclude eager loading, dependency resolution, Git enrichment, graph
analysis and publication, which `WOODS_PROFILE=1` reports as phases. The
extraction tasks print the same hash as one sorted line
(`Extractor timings (top 8 of N, total 65.3s): view_templates 12.4s, ...`)
so a slow field run can name the family to profile.

## Manifest schema readability

A full extraction reads model columns, schema headers and table units from the live database.
It records in `schema_readability` whether it could read each database it lists tables from.
That is every writable connection pool, whether or not a model reads it.
A database that only connection classes use, such as one holding SQL-only reporting tables,
is asked only whether it answers.
Models Rails itself defines (the migration bookkeeping classes before Rails 7.1, Active Storage and the other engines)
do not make a database count as modeled.

```json
"schema_readability": {
  "version": 1,
  "state": "unreadable",
  "databases": [
    { "name": "primary", "state": "empty" },
    { "name": "billing", "state": "readable" }
  ]
}
```

| `state` | Meaning |
|---|---|
| `readable` | Every database was listed. Each one a concrete model reads holds at least one table or view. |
| `unreadable` | At least one database is `unreachable` or `empty`. |
| `not_applicable` | There is no database to ask, as in an app without Active Record or without a configured connection. |

A database is `unreachable` when listing its tables raises.
It does not exist, refuses the connection, or the model has no connection pool.
Models on it are left out of the index, and so are its table units.
A database a concrete model reads is `empty` when it holds only `schema_migrations` and `ar_internal_metadata`.
That is a database that was created but never migrated.
Its models are published with `table_exists: false` and no columns, and it has no table units.
One missing table beside others is not unreadable: that model alone carries `table_exists: false`.

Only database configuration names and states are published.
Connection errors can name hosts, users and paths, so they go to the extraction log instead.
An older manifest has no key, and readers treat that as unknown, not as a problem.

An unreadable schema is reported in three places:
`woods:extract` prints a warning naming each database and the fix,
`woods:validate` lists the same warning (the index stays valid),
and [incremental readiness](INCREMENTAL_EXTRACTION.md#incremental-readiness) asks for a full extraction.
An incremental run or refresh over a readable index makes the same check against the live database
when it rewrites models, table units or view units, and refuses rather than publish them without columns.
To fix it, prepare the database (`bin/rails db:prepare`) and run `woods:extract` again,
or seed the index from a checkout whose database is ready (`rake "woods:seed[DIR]"`).

## One generation, pinned for the reader's whole life

Unlike `Woods::MCP::IndexReader`, a `PublishedIndex` never refreshes between calls. It resolves one generation at `.new`/`.open` time and every fact it returns, `units`, the table map, `generation_number`, `external_dependency_checksum`, comes from that one generation for as long as the reader is open. There is no `reload` and no auto-refresh: open a new reader to see a later publish.

Opening a numbered generation acquires that generation's `manifest.json` lock through the same retention protocol `Woods::PayloadStore#prune` respects (a shared advisory `flock`, taken read-only). The lock is held for the reader's whole lifetime, not just one read, so a publish's retention pass cannot remove the payload out from under a long-lived reader: `PayloadStore#prune` takes a non-blocking exclusive lock on the same file before removing a generation, and skips any generation it cannot lock. `#close` releases it (`ensure` in the block form), so a reader that is done reading stops holding the generation open.

**Not thread-safe.** A `PublishedIndex` instance is meant for one script or cop process reading one generation; it keeps no mutex around its lock file or its underlying `Woods::MCP::IndexReader`. Give each thread its own reader rather than sharing one.

## API

| Method | Returns | Notes |
|---|---|---|
| `.new(index_dir, generation: nil)` | reader, holding a lock | `generation:` pins a published `payloads/gen-N`; omit for the currently published one |
| `.open(index_dir, generation: nil) { |index| ... }` | the block's value | releases the lock in `ensure`, on return or exception |
| `.available_generations(index_dir)` | `Array<Integer>` | Published generations, ascending: see below |
| `.retention_pins(index_dir)` | `Array<Integer>` | Persistent `woods:pin[N]` pins, ascending; reads no payload. A pin whose payload was deleted outside Woods stays listed, so intersect with `.available_generations`. Raises `IOError` for unreadable or malformed pin state. See [persistent retention pins](INDEX_LAYOUT.md#persistent-retention-pins) |
| `#generation_number` | Integer | 0 for an index written flat (pre-2.0 layout) |
| `#close` | nil | Releases the retention lock; safe to call more than once |
| `#unit(identifier, type: nil)` | Hash or nil | The unit JSON, string keys; see the collision note below |
| `#units(type: nil)` | `Array<Hash>` | `_index.json` entries plus `"type"` |
| `#each_unit` | Enumerator or yielded unit hashes | Guarded bulk read of complete bodies, preserving actual types; corrupt or missing indexed units raise |
| `#edges(via: nil)`, `#each_edge` | `Array<Hash>` | Every forward edge with `through`, `through_db`, and `disable_joins`; an identifier shared by more than one type contributes one edge per owning type, never folded into a single deduplicated entry |
| `#dependents_of(identifier, via: nil)` | `Array<String>` | Reverse index |
| `#table_database_map` | `Hash` | Model table to database; empty on Rails 6.0 extractions |
| `#units_with(fact)` | `Array<Hash>` or nil | The typed units whose [graph node summary](INDEX_LAYOUT.md#node-summaries-unresolved-renders-and-action-facts) carries a fact, without opening a unit: `:unresolved_renders` answers `{ identifier, type, count }`, `:action_facts` answers `{ identifier, type, actions }`; nil when the generation's writer did not summarise it, so a reader falls back to `#unit`. A reader that already holds the raw graph (an `IndexReader#raw_graph_data`) gets the same answer from `Woods::PublishedIndex::NodeFacts.call(graph, fact)` without parsing it again |
| `#git_commits` | `CommitTable` or nil | The pinned generation's [commit table](INDEX_LAYOUT.md#commit-table); nil when it publishes none. Raises `CorruptArtifactError` for a symlinked, unparseable or unknown-schema file |
| `#external_dependency_checksum` | String | SHA-256 of the pinned payload's `manifest.json` |
| `#flow_entry_points(identifier, type:)` | `Array<String>` or nil | Entry points whose precomputed flow documents expanded this typed unit, from `flows/by_unit.json`; `[]` when none did, `nil` when the generation publishes no inverse. See [inverted flow membership](INDEX_LAYOUT.md#inverted-flow-membership) |
| `#flow_document(entry_point)` | Hash or nil | One precomputed flow document listed by `flows/flow_index.json`, string keys as published; `nil` without precomputed flows or for an unlisted entry point. Both flow readers raise `CorruptArtifactError` for an unreadable, malformed or symlinked artifact |

The reader wraps `Woods::MCP::IndexReader` with `auto_refresh: false`; the unit and graph shapes are the ones documented in [Extractor reference](EXTRACTOR_REFERENCE.md#extractedunit-field-reference).

What a reader returns is the caller's. `#edges` and `#dependents_of` build their records from a deep-frozen copy of `dependency_graph.json`, so a returned string cannot be changed in place (`FrozenError`), and `#dependents_of` returns a fresh array. Inside the gem, `Woods::DependencyGraph#to_h` hands out a snapshot whose containers and strings are all copies: mutating a snapshot, however deeply, changes neither what `#dependencies_of` answers nor what the next publish writes, and a mutated snapshot fed back through `.from_h` carries only the caller's own change.

### `#git_commits`: commits, timelines and co-change

`#git_commits` returns a frozen `Woods::PublishedIndex::CommitTable`, or nil when
the generation has no table. Nil means the history was unknown to the writer (no
`.git`, a shallow clone, an unresolvable worktree, an older writer), never that
nothing changed: an application with readable history and no recent commits
publishes an empty table.

| Method | Returns |
|---|---|
| `#commits` | Every published commit row, newest first |
| `#commit(sha)` | One row by full sha or a unique prefix of at least 4 characters (the 8-character `recent_commits` shas resolve) |
| `#commits_for(*paths)` | Rows that touched any of the paths, newest first |
| `#indexed_paths_for(sha)` | The indexed paths one commit touched, sorted |
| `#co_changes(*paths)` | `[{ "path" =>, "commits" => }]`: other indexed paths changed in the same commits, most first, ties by path |
| `#paths`, `#to_h` | The published `paths` index and the whole table |
| `#head`, `#since`, `#window_days`, `#max_commits`, `#max_files_per_commit`, `#truncated?` | What the table covers |
| `#line_stats?`, `#hunk_budget` | Whether file rows carry `additions`, `deletions`, `hunks` and `hunks_truncated` (#804), and the table-wide hunk bound |

```ruby
Woods::PublishedIndex.open(Rails.root.join('tmp/woods')) do |index|
  table = index.git_commits or next puts('no commit table (history unknown)')
  job = 'app/jobs/notify_subscribers_job.rb'
  mailer = 'app/mailers/mailing_list_mailer.rb'
  (table.commits_for(job) & table.commits_for(mailer)).map { |row| row.values_at('sha', 'author', 'message') }
  table.co_changes(job) # => [{ "path" => "app/mailers/mailing_list_mailer.rb", "commits" => 1 }, ...]
end
```

Paths are application-relative, like unit `file_path` values. Map a path to its
units through the graph of the same generation (`file_path` and `source_paths`),
not through the filesystem.

### `#flow_entry_points` and `#flow_document`: precomputed flows

Both flow readers use the pinned payload only, read through the bounded no-follow
reader the impact report uses, and parse each index once per reader. Absent
artifacts answer nil, which means the generation cannot say, not "no flows". A
present but unreadable, malformed or symlinked artifact, or a document whose
`entry_point` differs from the one requested, raises `CorruptArtifactError`. An
empty membership list is bounded evidence, not proof that no runtime path
reaches the unit.


### `#unit`: an identifier shared across types

`Woods::MCP::IndexReader#find_unit` keys its identifier map on identifier alone. If two type directories both list the same identifier (a model and a service both named `Foo`, for example), whichever type sorts last in `Woods::MCP::IndexReader::TYPE_DIRS` silently wins, and `unit(identifier)` returns that one. Pass `type:` to read a specific type's unit file directly and skip the collision entirely; `#table_database_map` always does this internally (`type: 'model'`), so a same-named non-model unit can never shadow a model's `table_name`/`database`.

A typed read goes through the MCP reader's own guarded path (`Woods::MCP::IndexReader#find_unit(identifier, type:)`),
not a second implementation.
A type directory or unit file that is a symlink, or a unit body naming a different identifier, raises `IOError`
instead of being served, and `_index.json` is validated against the manifest's `counts`.
A unit file the index lists but the payload lacks raises `Errno::ENOENT`, and one that will not parse raises
`JSON::ParserError`.
Treat `IOError`, `SystemCallError` and `JSON::ParserError` from `#unit` or `#units` as a corrupt payload.

### Actual unit types and directory families

Included in Woods `2.0.0`: `unit` and `units` accept actual published
`graphql_type`, `graphql_mutation`, `graphql_resolver`, `graphql_query`, and
`gem_source` types. Enumeration preserves each unit's actual type rather than
labeling every GraphQL member `graphql` or every gem source `rails_source`.
Check the loaded Git revision when testing a development checkout.

The existing `graphql` and `rails_source` filters remain directory-family
aliases: `graphql` selects all four GraphQL types; `rails_source` selects both
Rails and gem sources. Returned records keep their actual type. Use
`units(type: 'gem_source')` for gem sources only; to select Rails sources only,
filter `units(type: 'rails_source')` on each entry's `"type" == "rails_source"`.
Unknown types return no records, and an explicit GraphQL subtype never matches
another subtype. Enumeration continues to return index-entry fields, not full
unit source bodies.

Included in Woods 2.2 (#969): these two are the only family aliases. `route`
is the route unit type, so `unit(id, type: 'route')` and `units(type: 'route')`
no longer return the `route_file` units that share the `routes/` directory.
Select those with `route_file`, or call `units` with no type and filter on
`"type"`. There is no plural `routes` selector. An older index whose `routes/`
entries carry no `type` is labelled by reading each unit, so it lists the same
way.

### `available_generations`: published means published

A generation is listed only when both hold:

* its number is at or below the pointer `generation.json` currently names;
* its `payloads/gen-N` directory holds a `manifest.json`.

A directory numbered above the pointer (a payload built but never bumped to) and a directory missing its manifest (an interrupted or corrupted publish) are never listed, and `.new(index_dir, generation: N)` raises `ArgumentError` for either. Retention itself is bounded by `WOODS_PAYLOAD_RETENTION` (default 3).

A *missing* `generation.json` is not an error: it means a flat (pre-2.0) index, generation 0. A `generation.json` that **exists but will not parse**, or parses but does not describe a generation (no integer `number`, a non-string field), is different, a corrupt install, not an empty index, so `.available_generations` and `.new`/`.open` raise `Woods::PublishedIndex::CorruptPointerError` naming the file's path instead of silently reporting zero published generations. The check is `Woods::Generation#current!`, the same strict read every long-lived Woods reader performs.

### Durability: the pointer is the commit point

The pointer is not only what makes a generation *visible*, it is what makes it *durable*.

Payload files are written through `Woods::AtomicFile.write` with `durable: false`: a temp file, a chmod to the final mode, and a rename, but no `fsync`. Immediately before `generation.json` is written, the writer flushes the whole payload directory once with `Woods::AtomicFile.sync_directory_tree`, and then writes the pointer durably.

So the contract a reader can rely on is:

> When `generation.json` is durable, every file in the payload it names is durable.

What that gives up is an individual payload file being durable *before* the pointer exists. Nothing reads a payload file in that window: every reader resolves through the pointer, and a crash there leaves an unreferenced partial payload that the next run prunes. The saving is large, since two forced flushes per file is about 8.9ms each on btrfs, or 71s for 8000 units against 1s for one flush.

`sync_directory_tree` tries `syncfs(2)` through Fiddle, then `sync -f <dir>`, then a bare `sync`, then an `fsync` on every file in the tree. The last resort is what keeps this honest: the chain never silently does nothing, it only gets slower.
With Bundler on Ruby 3.4 and later, Woods uses the native path if Fiddle is in the bundle or already loaded.

A file whose readers do **not** resolve through the pointer keeps its own `fsync`: `generation.json` itself, the watch daemon's `watch_status.json`, the update check cache, the Obsidian and Unblocked exports, Notion sync state, temporal snapshots, `checkpoint.json`, and MCP task records. Set `durable_payload_writes = true` to pay the per-file `fsync` on payload files as well; it cannot disable the publish flush.

## Keying a RuboCop cache on the index

RuboCop caches offenses per file and invalidates the cache when a cop's `external_dependency_checksum` changes. `rubocop-rails` uses this to re-run schema-aware cops when `db/schema.rb` changes. The same pattern works against Woods: the pinned payload's `manifest.json` is rewritten through `AtomicFile` on every publish, so its digest is the checksum.

### Worked example: `Multidb/ForeignKeyAcrossDatabases`

The cop flags an `add_foreign_key` in a migration whose two tables resolve to different databases. The table-to-database map comes from the index (`metadata.database` on model units), so the cop never boots Rails. A `:through` association's edge carries the same join rule under `through_db`: the through model can resolve to a database that differs from either end, so a check built on `#edges` rather than `#table_database_map` needs that value to catch the same class of cross-database join.

```ruby
# lib/rubocop/cop/multidb/foreign_key_across_databases.rb
# frozen_string_literal: true

require 'woods/published_index'

module RuboCop
  module Cop
    module Multidb
      # Flags `add_foreign_key :from, :to` when the two tables live in
      # different databases. MySQL and PostgreSQL both refuse the constraint
      # at the database level; catching it in review is cheaper.
      class ForeignKeyAcrossDatabases < Base
        MSG = 'Foreign key from `%<from>s` (%<from_db>s) to `%<to>s` (%<to_db>s) crosses databases.'
        RESTRICT_ON_SEND = %i[add_foreign_key].freeze

        def_node_matcher :foreign_key_tables, <<~PATTERN
          (send nil? :add_foreign_key ${sym str} ${sym str} ...)
        PATTERN

        def on_send(node)
          foreign_key_tables(node) do |from_node, to_node|
            from = from_node.value.to_s
            to = to_node.value.to_s
            from_db = table_databases[from]
            to_db = table_databases[to]
            next if from_db.nil? || to_db.nil? || from_db == to_db

            add_offense(node, message: format(MSG, from: from, from_db: from_db, to: to, to_db: to_db))
          end
        end

        # RuboCop re-runs the cop on every file when this changes, and the
        # pinned manifest changes on every Woods publish.
        def external_dependency_checksum
          index.external_dependency_checksum
        rescue ArgumentError
          'no-woods-index'
        end

        private

        def table_databases
          @table_databases ||= index.table_database_map
        rescue ArgumentError
          {}
        end

        def index
          @index ||= Woods::PublishedIndex.new(File.join(Dir.pwd, 'tmp/woods'))
        end
      end
    end
  end
end
```

Register it in `.rubocop.yml` with `require: ./lib/rubocop/cop/multidb/foreign_key_across_databases` and enable `Multidb/ForeignKeyAcrossDatabases` for `db/migrate/**/*.rb` and `db/*_migrate/**/*.rb`.

Keep the index current in CI so the cop sees the same generation the app runs on:

```ruby
# config/ci.rb (Rails 8.1)
step "Woods: refresh", "bin/rails woods:incremental"
step "Style", "bin/rubocop"
```

A memoized cop instance holds its `PublishedIndex` (and its retention lock) for the process's lifetime; RuboCop runs each cop once per process, so there is no explicit `close` call above.

## Comparing two generations

`generation:` pins a retained payload. Two readers over two generations are the base for [`woods:check:moved_messages`](#moved-message-check), and for any check that asks "what changed between these two publishes".

```ruby
before = Woods::PublishedIndex.new(dir, generation: 41)
after = Woods::PublishedIndex.new(dir, generation: 42)
added = after.units.map { |u| u['identifier'] } - before.units.map { |u| u['identifier'] }
before.close
after.close
added
```

Retention is `WOODS_PAYLOAD_RETENTION` generations (default 3). Raise it on a CI runner that compares against an older baseline, or the older side of the comparison may no longer be published.

## Impact range core (development)

`require 'woods/impact/report'` exposes
`Woods::Impact::Report.compare(index_dir, from: 'gen:41', to: 'now')`.
This is the first bounded slice of [W-12](https://github.com/lost-in-the/woods/issues/762),
covering retained endpoint resolution, typed unit comparison and immutable JSON,
with bounded reverse propagation and retained flow evidence in a follow-up slice.
It does not complete W-12. See the [version 1 contract](https://github.com/lost-in-the/woods/blob/3e36cd22de5b1e484bacb913c4ad827d9f726d80/docs/design/IMPACT_REPORT.md)
(source checkout only, pinned) for selectors, fields, coverage gaps and
dependency boundaries.

## Moved-message check

`woods:check:moved_messages` opens two retained generations through `Woods::PublishedIndex` (block form, so both readers' retention locks always release) and reports every public method name that looks like it moved from one unit to another while a `:test_coverage` edge did not follow.

The task does not boot Rails. Pass `WOODS_OUTPUT` for a custom index; an explicit
relative value is relative to the command's working directory. Without it, the
Woods 2.1 #591 fix selects `tmp/woods` beside the loaded Rakefile, including
`rake -f /app/Rakefile` from another directory. Earlier builds used the invoking
directory instead; pass an absolute output path on those builds.

Each row is a **candidate move into a unit without mapped tests**, never a proven coverage loss: the check matches on method name and kind alone, so two unrelated methods that happen to share both look identical to a real move. Reported only when the source unit was covered before and the destination is not covered after; a method that was never covered is not a regression this check owns. `WOODS_CHECK_STRICT=1` exits 1 on any finding, but the check stays heuristic either way, strict mode changes the exit code, not the confidence of a row.

```bash
bin/rails woods:check:moved_messages              # previous retained generation vs the published one
bin/rails "woods:check:moved_messages[41,42]"     # explicit generations
WOODS_CHECK_STRICT=1 bin/rails woods:check:moved_messages   # exit 1 on findings, for CI (still heuristic)
WOODS_CHECK_JSON=1 bin/rails woods:check:moved_messages     # also print findings as JSON
```

With no `[from,to]` given, the generations default to the latest two from `available_generations` (a pure function, `Woods::Checks::GenerationResolution`, picks them); an index with fewer than two retained generations exits 1 with a message naming `WOODS_PAYLOAD_RETENTION` as the fix. A `generation.json` that will not parse raises `Woods::PublishedIndex::CorruptPointerError`, named by the task before it propagates, rather than being swallowed as "no findings".

### Which key holds which method list

The check reads three metadata keys and normalizes them to one `[name, kind]` shape before matching, so an instance method never collides with a class method of the same bare name:

| Extractor family | Key | Shape |
|---|---|---|
| Services, POROs, managers, decorators, policies, validators, concerns, Pundit policies, lib units | `public_methods` | Regex-extracted; a class method is a bare name **prefixed with `self.`** (`"self.build"`), an instance method is bare (`"run"`) |
| Services, POROs, managers, decorators, policies, validators, concerns, lib units | `class_methods` | Regex-extracted `def self.foo` names, prefix already stripped |
| Concerns, models | `instance_methods` | Bare names; models get this from runtime introspection (`instance_methods(false)`, filtered), a wider list than the regex-based extractors produce |
| Phlex components, ViewComponents | `public_methods` | Runtime introspection (`public_instance_methods(false)`); always bare, since these extractors only ever report instance methods |

Model units carry both `instance_methods` and `class_methods` from runtime introspection, no `public_methods` key, and it is the widest of the method lists: every instance and class method the model responds to, not just the ones a source-regex can see.

| Situation | Reported |
|---|---|
| `total` left `Checkout` (covered) and appeared in `Pricing` (not covered) | yes |
| Same move, `Pricing` covered by a test_mapping unit | no |
| `total` was never covered before the move | no |
| Method renamed in place | no (nothing gained it) |
| An instance method and a same-named class method swap units | no (kind mismatch) |
| A `self.build` public method reappears as a `class_methods` entry named `build` | yes, `kind: :class` (normalized to the same signature) |

Temporal snapshots (`snapshot_diff`, `unit_history`) store content hashes only, so they cannot see a moved method; that is why the check reads payload generations. Keep at least two retained generations (`WOODS_PAYLOAD_RETENTION`, default 3).
