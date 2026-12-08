# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

### Fixed

- Incremental extraction, watch daemon, hooks refresh, and worktree seeding now discover application autoloaded source roots outside `app/` and `lib/` (such as Packwerk `packs/`), so edits under autoloaded pack roots are no longer ignored (WDS-239).

### Performance

- Precompute per-generation lexical tallies (`lexical_tallies.json`) with a shared vocabulary table during full and incremental extraction so cold lexical-mode MCP launches skip live corpus tokenization while verifying per-unit field digests (WDS-118).
- Let MCP reader tools and resources answer as soon as `IndexReader#warmup!` completes instead of waiting on lexical retriever warm-up (WDS-268).
- Reassemble only controller flows whose published inverse (`flows/by_unit.json`) steps into content-changed units, structural/action-source holders, or resolution-changed targets rather than walking the 3-hop graph radius (WDS-238).
- Gate wholesale `:jobs` hybrid discovery on a canonical digest of live job runtime facts (`manifest.json` `jobs_runtime_digest`), skipping full job re-extraction on unrelated Ruby edits (WDS-9).
- Build route helper maps lazily on first use across route-helper-resolving extractors instead of eagerly in `initialize` (WDS-237).
- Walk Prism ASTs directly in `CallbackAnalyzer#analyze` and parse model/concern segments lazily via `Woods::ParseCache`, converting only matched callback method subtrees for operation extraction (WDS-98).
- Wake the watch daemon's heartbeat thread immediately via a `ConditionVariable` on stop instead of sleeping out its heartbeat tick (WDS-234).

### Documentation

- Clarify the `2.2.1` `UnitFileRead` changelog entry and reopen `main` at `2.2.2.alpha` after the `2.2.1`, `2.1.2`, and `1.6.6` security releases.

## [2.2.1] - 2026-12-11

### Documentation

- Pin the reviewed `1.6.5` and `2.1.1` security maintenance candidates after complete protected-branch CI and reopen `main` at `2.2.1.alpha`; retain exact-artifact, fresh tag CI, and protected publication gates.

### Fixed

- A typed unit read raises `IOError` for every listed unit file it cannot read, as its other payload guards do.
  This covers `Woods::PublishedIndex#unit` with a type, `#units` where it reads a unit body, `#each_unit`, and
  `Woods::MCP::IndexReader#find_unit` with a type.
  A missing unit file raised `Errno::ENOENT`, one that would not open raised another `SystemCallError`
  (`Errno::EACCES`; `Errno::ELOOP` for a symlink at the name when it is opened), and one that would not parse or was
  not UTF-8 raised `JSON::ParserError`.
  The message names the type directory and the original error class (`missing unit file: models/ (Errno::ENOENT)`),
  and the `cause` is cleared when it could echo host paths or file bytes.
  An identifier the index does not list still answers nil, and MCP tools still answer `corrupt_artifact`.

### Security

- Harden git subprocess invocations with `core.fsmonitor=false`, `core.hooksPath=/dev/null`, `core.pager=cat`,
  `diff.external=`, `protocol.ext.allow=never`, `protocol.file.allow=never`, `core.sshCommand=false`, `--no-ext-diff`,
  and safe ref validation.
- Enforce `SourceFile.read_contained` symlink containment and `SafeYaml` alias-bomb bounds across file-reading
  extractors, and redact sensitive runtime middleware arguments in `MiddlewareExtractor` (`MiddlewareArgument`).
- Harden `HostGuard` against hex/octal/shorthand IPv4 and unbracketed IPv6, block `::ffff:0.0.0.0` in `Qdrant`,
  reject path/query/control injection in Qdrant collection names (while allowing `.` and `@`), and redact credentials
  in provider and `ProviderUnreachable` error messages.
- Require a non-empty `Host` header in `OriginPolicy` (HTTP/1.0 requests without `Host` now return 403), validate
  Docker Compose service names in `ClientEntry`, and harden `plugin/hooks/woods-refresh.sh` against symlinked output
  directories and queue entries.
- Enforce `IndexFile` containment on `PublishedIndex` generation catalogs and SQLite metadata-store subdirectories
  (GHSA-rpgc-qqc3-hw7h), and keep `ConnectionOwnership` exchange locking across HTTP providers (GHSA-cgjr-cr5w-6qq3).
- Bound MCP `IndexReader#search` regex timeouts (`0.1s`), Phase-1 wall-clock scans, and Ruby < 3.2 literal fallback
  for quantified/backreference patterns (reported in `:note`), strip control/bidi characters in `ServedIdentity` and
  hook context, and sanitize Mermaid diagram output in `Diagrams` and `RubyAnalyzer::MermaidRenderer`.
- Raise runtime dependency floors to `json >= 2.21.2, < 3` and `msgpack >= 1.8.7, < 2`, update `SECURITY.md` to list
  `2.2.x` as the current release line, and bump `site/Gemfile.lock` `addressable` to `2.10.0`.
- The Ollama and OpenAI adapters and the Qdrant store now give their persistent connection to one request at a time.
  `woods-mcp-http` runs tool calls on several server threads, and they share one provider and one store.
  Each adapter holds a per-instance lock across the whole exchange: client creation, the request, the response
  read, a discard and the one retry.
  A connection is reused only after an exchange that completed normally; any other exit closes it.
  A connection opened before a fork is not reused or closed by the child; the child opens its own.
  Waiting for a busy connection has a deadline, `connection_wait_timeout` (default 30 s).
  A caller still waiting at the deadline fails at once with `embedding provider busy` (`Qdrant store busy` for Qdrant).
  The embedding error is not retried, and the retry wrapper's circuit breaker counts it, so after five consecutive
  failures new semantic calls are refused at once for a minute.
  The pgvector store runs every statement on its one ActiveRecord connection under the same kind of lock.
  It reconnects only a connection Woods opened itself (`WOODS_PG_URL`), never one the host passed in.
  The in-memory vector store locks writes against searches.
  This applies to semantic retrieval in `woods-mcp-http`; the stdio server and lexical mode are unchanged.
  Until upgrading, run `woods-mcp-http` with `PUMA_MAX_THREADS=1`.
  A host-injected provider or store must be thread-safe on its own; see the configuration reference.
- An untyped unit read refuses a unit file it cannot trust, as a typed read already did.
  `Woods::MCP::IndexReader#find_unit(identifier)`, `Woods::PublishedIndex#unit(identifier)`, MCP `lookup` without
  `type`, the `codebase://unit/{identifier}` resource, the `trace_flow` entry check, `framework` and `recent_changes`
  now raise `IOError` (`corrupt_artifact` over MCP) for a unit file or type directory that is a symlink, a body
  naming another identifier, and a file that is missing, unreadable, not UTF-8 or will not parse.
  A deep `search` skips such a unit and reports `unreadable_or_corrupt_source`.
  The flow reader behind `trace_flow`, the `diagram` tool's lifecycle hops, `woods:flow` and `precompute_flows`
  refuses the same unit files, and a unit the dependency graph lists without a file, so the flow or diagram fails
  (`corrupt_artifact`, an aborted run or a best-effort `flow_failures` entry) instead of coming out shorter.
  Index reads whose content can reach a client or an export now share one guarded read (`Woods::IndexFile`): it
  refuses a path that is absolute or leaves the index, a symlink below the index root, and a file that is not a
  regular file, naming the index-relative path and never the file's content.
  A payload or dump directory may still be a link that resolves inside the index root, as the layout documents.
  It covers precomputed flow documents (`trace_flow` reassembles instead), the flow documents an incremental run
  reads back (the run aborts), the legacy embedding input including a linked directory in it (`woods:embed` stops
  as incomplete) and each `_index.json`.
  A refused `dumps/latest` pointer or `woods.json` stops MCP boot with a one-line message, and `woods:embed` and
  `woods:embed_incremental` with one line and exit 1; a vector or metadata dump refused after boot is a failed
  hydration.
  The served artifacts use it too: the manifest, dependency graph, graph analysis, `SUMMARY.md`, `skipped_files.json`,
  `flows/top_level_constants.json` and `git_commits.json` (`corrupt_artifact` over MCP), the flow and impact
  artifacts, the served identity, the boot graph store, task records, snapshots (skipped with a warning, as a corrupt
  one is), session files and the watch and supervision records.
  A `woods.sqlite3` snapshot database, or one of its journal files, that is a link or not a regular file is never
  opened: the server starts without snapshot tools and says why in one line, and an extraction skips its snapshot.
  An incremental run reads the previous generation's unit files, type indexes, graph and flow index the same way
  before it republishes them, and stops instead of copying a file from outside the index into the new generation.
  Seeding a new payload from the published payload or a flat index, and seeding a worktree index, refuse a
  symbolic link or special file in what they copy from, on every platform, instead of copying what it points at,
  and refuse a payload pointer that resolves outside the index.
  Woods also refuses to create, write or remove a file below the index through a directory link: payload stages and
  generations, unit and flow files of a flat publish, `snapshots/`, `tasks/`, `dumps/` and self-map views and
  reports. Only the payload and dump directories may be a link, and only one that stays inside the index, as their
  reads allow. A link to a file is never written through, since each write renames a new file over it, and the
  seeded private key is never moved into a directory linked at its name.
  Every other read of, append to or lock file under the index is guarded the same way: `generation.json` (a linked
  one is an invalid marker), the pipeline lock and its guard, generation pins, task, session and watch claim locks,
  the pipeline guard state, the feedback and Console audit logs, sync manifests, the SQLite metadata database and its
  journals, `woods:validate`, `woods:stats` and `woods:flow`, and the embedding checkpoint.
  A pipeline guard (its state directory and file), a session store (its directory, files and lock, judged before
  every operation) and a pipeline lock built for a directory of its own are judged wherever they are: none of
  those directories may be a link. The index writer's lock lives in the index directory itself, which may be a link.
  A relative guard state or session directory such as `.` is resolved once, when the guard or store is created.
  A guard whose state directory is refused reports `cooldown_state_dir_refused` to the pipeline tools and to
  `pipeline_repair`, naming the remedy (a real `state_dir`), instead of corrupt state.
  A feedback or Console audit log is guarded so when its path is below the index a server serves or below the
  configured output directory; anywhere else, a link or a device such as `/dev/stdout` included, it is opened as
  before. A Markdown or Obsidian vault below the index directory, its default place, is
  never written, read or swept through a linked vault root or a linked directory inside it; a vault configured
  outside the index is used as before.
  A malformed index file is named by its error class, never by the parser's message, which could quote its bytes:
  not in an error, its cause, a warning, a report or a status field such as `woods_status.hydration`.
  `woods:validate`, `woods:stats` and `woods:flow` stop on such a file with one line naming it and the error class.
  Every index file Woods parses, and every row of the SQLite stores in the index, goes through one helper, so the
  error that reaches any output, rake's included, names the file and the class only.
  An index file of the wrong top-level shape, such as an array where an object belongs, is refused the same way
  before any method is called on it. A message about a value read from `woods.json`, a sync manifest, a commit
  table or a dump header names the field and what Woods accepts, never the value it read.
  `woods_status`, boot and reload reasons, the pipeline log and the vault export name an error Woods did not raise
  by its class only, since its message can carry a value read from a file.
  Index-reading rake tasks now exit with one line, instead of raising the error, when an index file holds a value of
  the wrong shape inside it: the line names the error class and the Woods source line; `rake --trace` shows the error.
  A unit file that cannot be read is named by its type directory; a system error names the Woods file it concerns.
  A system error is reported by its class, since its path can carry a name read from the index.
  A worktree seed is staged inside the target index directory, so it is renamed into place on one filesystem; a
  rename that still crosses filesystems falls back to a full extraction with a reason that names no host path.
  Saved impact reports now work in an index directory that is itself a link, as every other index read does.
  These refusals cover symbolic links, files that are not regular files, and in-place writes to a hard-linked file;
  reading a hard-linked file is allowed. Replacing a path between the check and the use is out of scope.
  Woods 1.0.0 through 2.1.0 followed a symlink in the index directory on these reads, so they could return a file
  from outside the index; placing one needs write access to the index directory.
  An identifier the index does not list still answers nil or `not_found`, and an identifier listed under two types
  resolves to the same unit as before.

## [2.2.0] - 2026-12-04

### Upgrade Notes

- **Read these before upgrading from 2.1.** Run one full `woods:extract` after upgrading: `woods:incremental` and `woods:refresh` refuse an index written by 2.1 that carries qualifying Ruby source units until it has run (an index with none can proceed with an empty baseline). These changes can affect existing callers, and each is described in full below:
  - **Console MCP server removed in 2.2.0:** setting `console_mcp_enabled = true` raises `Woods::ConfigurationError` at boot; see `docs/CONSOLE_REMOVED.md`.
  - Migration, database view, event, HTTP-call and mixin edges carry new `via` kinds.
  - `lookup` and `domain_clusters` return less by default; each answer says how to page or raise it.
  - `incremental_blast_radius_depth` defaults to `:structural`. Set it to `nil` for the previous closure.
  - A full extraction that cannot open a payload directory raises instead of writing a flat index.
  - `Woods::PublishedIndex#unit(identifier, type:)` refuses a unit it cannot trust; the untyped call does not check.
  - `recent_changes` labels each row with its unit's own type (`gem_source`, `graphql_mutation`), not its directory.
  - `Woods::MCP::Server.build` returns before the reader warm-up. Pass `warmup: :before_handshake` for the previous behaviour.
  - Lexical-mode metadata-store records are deeply frozen.
  - `metadata.inlined_concerns` holds full concern names, and a module that extends `ActiveSupport::Concern` is a `concern` unit wherever it lives.
  - `woods-mcp-start` refuses an index recorded by another checkout unless given `--allow-mismatch`.
- An index can hold absolute, machine-local paths, so don't share, commit or copy an index (or a Markdown export of one) to another machine without sanitizing it first. Extraction makes paths relative only when they are under `Rails.root`. A path outside it is published as it is, and it can include a home directory, a user name or the gem install location (#1012). These fields carry such paths: `file_path` of every unit whose source is outside the app root, which covers `rails_source` and `gem_source` units and models or other classes a gem or framework engine defines (for example Active Storage's models), in the unit file, the type's `_index.json` and `dependency_graph.json` (`nodes.<id>.file_path` and the `file_map` keys); the `file:` front matter of those units' Markdown notes, and the `_woods/dependency_graph.json` copy in the export; `metadata.root_path` and `source_code` of `engine` units; `metadata.middleware_details[].args` and `source_code` of `middleware` units when a middleware takes a path argument, such as the static file root; `metadata.queue` and `metadata.container.queue` of a job whose queue name is a block (the block's label includes its file); and `root` in `manifest.json` and `source_inputs.json`, which is the app root itself. Remove or rewrite these fields before you hand an index to anyone else.
- `Woods::MCP::Server.build` no longer warms the index reader and retriever before returning: `warmup:` now takes `:after_handshake` (the default, also `true`), `:before_handshake` or `:none` (also `false`). The packaged launchers (`woods-mcp`, `woods-mcp-start`, `woods-mcp-http`, `bin/woods-self-mcp`) use the default. An embedding that relied on `build` returning a warmed server passes `warmup: :before_handshake`, which warms synchronously and lets a warm-up exception propagate as before. Over stdio, run the built server through `Woods::MCP::StdioTransport` (both packaged stdio servers already do) so the warm-up starts only after the `initialize` response is flushed. Unknown `warmup:` values raise `ArgumentError`. A client of lexical `codebase_retrieve` can now receive a non-error `warming` result (`structuredContent.data.status: warming`, `retryable: true`, no sources) when it calls past `WOODS_MCP_HYDRATION_WAIT_SECONDS` during the startup warm-up; retry the call.
- Model callback `side_effects` and `analysis_status` can change for existing model units; no key or identifier changes.
  Run a full `woods:extract` after upgrading: an incremental run corrects only the models it re-extracts.
  State machine `transition_callbacks` `side_effects` and `unanalysed` can change the same way.
- Units whose source writes a compact declaration inside its own namespace module change identifier.
  `module Billing; class Billing::Invoice` is now `Billing::Invoice` instead of `Billing::Billing::Invoice`.
  An incremental run renames only the files it re-extracts.
  Run `woods:extract` once after upgrading to rename every affected unit.
  Edges from other units already name the real constant, and resolve once its unit carries that name.
- The default `source_reference_callers` policy lets components reference components. The policy is recorded in `source_references.json`, so an index written under the earlier default refuses `woods:incremental` and `woods:refresh` with the full-extraction diagnostic until one `woods:extract`; the previous generation stays active meanwhile. An application that configured `component:` or `view_component:` explicitly is unaffected.
- `metadata.inlined_concerns` on model and controller units now holds full concern names. An un-namespaced concern is unchanged (`Auditable`); a namespaced one changes from `MoneyColumns` to `Canopy::MoneyColumns`. A consumer that matched these entries by short name, or demodulized a concern unit's identifier to compare with them, should compare full names. Units in an existing index keep the short names until each is re-extracted; run `woods:extract` to rewrite them all at once.
- A module is now a `concern` unit when it extends `ActiveSupport::Concern`, wherever it lives, as well as when it lives in a concerns directory (#996). Woods checks the loaded module by name (`singleton_class.include?(ActiveSupport::Concern)`), so `extend ::ActiveSupport::Concern` counts and a comment or string that mentions it does not. **Some `poro` and `lib` units become `concern` units:** a module outside `app/**/concerns` that extends `ActiveSupport::Concern` moves from `poros/` (or `libs/`) to `concerns/`, and its typed identity changes from `poro:` (or `lib:`) to `concern:`; its identifier is unchanged. Such a module is published once, as a concern, even when nothing includes it, and `inlined_concerns` entries and `include` edges that name it now resolve to that concern unit. PORO module units no longer carry `metadata.active_support_concern`. On concern units, `metadata.concern_type` and `uses_active_support` now follow the loaded module itself rather than any `extend ActiveSupport::Concern` text in its file. A file under a concerns directory whose hook or method names appear only in comments is no longer a concern unit. **Limit:** a module that is never loaded (for example a `lib/` file outside the autoload paths) has no runtime answer and keeps its current type; that is not a claim about what it is. Run `woods:extract` once after upgrading; an incremental run moves only the modules it re-reads.
- **Console MCP removed:** an application that turns the Console on stops at boot with one line,
  `The Woods Console MCP server was removed in Woods 2.2.0. See docs/CONSOLE_REMOVED.md for the cleanup steps.`
  - **Raises:** `console_mcp_enabled` or `console_embedded_read_tools` set to a true value, and constructing
    `Woods::Console::RackMiddleware` (a hand-written mount).
  - **Accepted and ignored:** every other former `console_*` setting, and `false` or `nil` for those two,
    so an initializer that only turned the Console off keeps booting. Each reads back as `nil`.
    `Woods::DEFAULT_CONSOLE_REDACTED_COLUMNS` and `Woods::DEFAULT_CONSOLE_BLOCKED_TABLES` remain, empty.
  - **Exit 1 with the same line on stderr:** `rake woods:console`, `exe/woods-console` and `woods-console-mcp`.
  - **Clean up:** remove the Console MCP client entry, the Rack mount, `WOODS_CONSOLE_MCP_TOKEN` and the
    `console_*` settings, as `docs/CONSOLE_REMOVED.md` lists.
  - **Embedders:** `Woods::Console::CredentialScanner` is now `Woods::CredentialScanner`, without the
    credential-index layer the Console alone used.
- Controller `metadata.actions` no longer lists public methods a gem DSL defines (for example `expose` readers),
  and they get no flows. Run one full `woods:extract` to drop them from every controller.
- Two tool calls return less by default than in 2.1, and each says so in its answer.
  An agent follows the paging the answer describes; a program that read the whole result from one call should
  page or raise the limit.
  - **`lookup`** answers a full rendering longer than 40,000 characters in pages, each naming the next `page` and
    its `answer_id`.
    Pass `max_chars`, or set `WOODS_MCP_LOOKUP_MAX_CHARS` (`0` turns paging off).
  - **`domain_clusters`** returns the 20 largest clusters and at most 50 members, entry points and boundary edges
    each, with `has_more` and `*_omitted` counts.
    Pass `limit`, `offset` and `member_limit`, or set `WOODS_DOMAIN_CLUSTERS_LIMIT` and
    `WOODS_DOMAIN_CLUSTERS_MEMBER_LIMIT`.
    `graph_analysis.json` still holds every cluster.
- `dependents` adds a server-side family for every row and a `dependent_counts` summary over the whole traversal (not the page). Each row but the root carries `family`: `code`, `tests`, `schema`, `docs` (agent instruction files such as `AGENTS.md` are `doc` units) or `other`; the families add up to `dependent_counts.total`. `dependent_counts.headline` is a new number: it counts `code` rows only, with `mapped_tests` beside it. A mapped test is a `test_mapping` row reached through `test_coverage`; it also carries `mapped_test: { via: "test_coverage", direction: "test_to_subject" }` and text renderers mark it "(Mapped test)". Mapped tests stay listed, so the rows a call returns are unchanged. The new `config.reverse_includes_tests` (default `false`, or `WOODS_REVERSE_INCLUDES_TESTS` for a server without the host initializer; an unrecognized value warns and is ignored) adds mapped tests to the headline; it is read per query, never by extraction, so changing it needs no re-extraction. `woods_status` reports it as `features.reverse_includes_tests`. After a budget cutoff `exact` is false, `bound` is `lower_bound`, and text renderers print `at least`. A client that compared its own row count with another number should read `headline` as "recorded code dependents", not as the number of rows. `dependencies` is unchanged.
- A direct `Woods::Extractor#refresh`, `#extract_changed` or `#extract_all` call now waits for the index writer lock
  to publish (`WOODS_LOCK_WAIT`).
  When the lock stays held, or another writer published meanwhile, the call publishes nothing and returns normally.
  The previous generation stays active, and the extractor records the failure as a `Woods::ExtractionError`.
  Call `raise_on_publication_failure!` on the extractor after the run to raise it, then retry.
  `Woods.extract!`, `Woods.extract_changed!` and the rake tasks already do this.
- Four kinds of dependency edge changed, so a program that walks the dependency graph or a unit's `dependencies`
  by `via` finds different edges after upgrading.
  - **Migrations and database views** point at `database_table` units: `via: migrates` from a migration,
    `via: view_source` from a view.
    The `via: table_name` and `via: reference` edges to a model remain only where a model owns the table today.
    Follow `migrates` or `view_source` to reach a table.
  - **Events** depend on the classes that publish and subscribe to them (`via: published_by`, `via: subscribed_by`).
    The `code_reference` edges from event units are gone.
  - **HTTP calls** from services and jobs to the symbolic `http_api` target are `via: external_call`, not
    `code_reference`.
  - **Mixins** written as a constant in `include`, `extend` or `prepend` are `via: include` or `via: extend`, not
    `code_reference`, for every unit type the source-reference pass covers.
  A program that found these relationships through `code_reference` or `table_name` should filter on the new kinds.
  Run one full `woods:extract` after upgrading so every unit carries the new edges.
- Flow target resolution changed (#967), and `trace_flow` clients can see it in three places. Run a full extraction to refresh precomputed flows.
  - **Some flows are shorter.** With `precompute_flows` on, a call whose single-segment receiver matches one app unit by short name, while the booted app already defines a top-level constant of that name (`I18n.t` beside `Lint::I18n`), is no longer expanded into the app unit. The step stays in its caller's `operations` with `ambiguous_candidates`, and the steps that used to follow it are gone. Rooted calls (`::Billing::Invoice.create!`) now expand where they used to be dropped, so some flows gain steps too.
  - **`ambiguous_candidates` can name a constant that is not a unit.** The top-level candidate comes first and is spelled rooted, for example `["::I18n", "Lint::I18n"]`. `lookup` does not resolve `::I18n`; it is a constant the app defines (often a gem's), not an indexed unit. Every other entry is still a unit identifier.
  - **A new optional artifact, `flows/top_level_constants.json`,** is published beside `flow_index.json` as `{ "top_level_constants": [...] }`. Flow assembly without Rails (`trace_flow` on demand, `diagram`, `woods:flow`) reads it so it reaches the same answer as the precompute. Indexes without it resolve as before. `woods:validate` reports it if it is malformed, and a malformed file makes `trace_flow` answer `corrupt_artifact` for flows it assembles on demand.
- Request flows continue a `super` call only through the `super_source` an extraction records.
  An index extracted before this release has none, so its flows stop at each `super` call.
  They show it as an unresolved `dynamic_dispatch` of `super`, not as a guessed body.
  Run a full `woods:extract` to record `super_source` for every controller.
- An index extracted before this release also has no `column` in `action_sources`.
  Its flows read no body for an action defined twice in exclusive branches of one line, rather than guess a branch.
  The same full `woods:extract` records it.
- Lexical-mode metadata-store records, including nested Hashes, Arrays and Strings, are now deeply frozen. Callers that mutate retrieved records must deep-copy the structures they need to edit before changing them.
- One full `bin/rails woods:extract` after upgrading to 2.2.0 refreshes all extraction improvements that an
  incremental run applies only to re-extracted units (individual details follow below where schemas change):
  - Model callback `side_effects`/`analysis_status` and state machine `transition_callbacks` now follow the
    method body Ruby dispatches, including prepended overrides and `super` chains (#1118, #1140).
  - Compact class and module declarations inside their own namespace module publish their real constant
    identifiers (#1120).
  - Controller `action_sources` record `super_source` and `column` so request flows follow dispatched action
    bodies and `super` calls (#1121).
  - Model `scopes` entries record `confidence` and verified scope ownership (#1122).
  - Method tables (`metadata.methods`) include wrapped, conditional and block definitions with `candidate`
    markers for path-dependent definitions (#1126).
  - Normalized AST traversal keeps every evaluated child expression and nested enqueue operation, refreshing
    precomputed flows, callback `operations`, method effects and call graphs (#1133).
  - Controller and mailer `metadata.filters` publish the narrowed `only` scope of stacked filters and the later
    `line` of redeclared filters, keeping request flows aligned with Rails (#1153).
- A full extraction that cannot open a new payload directory now raises `Woods::ExtractionError` and leaves the
  published generation unchanged.
  In 2.1 it warned and wrote the index flat into the output root, which is not atomic.
  A `woods:extract` or `Woods.extract!` caller that relied on the flat fallback should fix what stops the payload
  directory from opening, or set `WOODS_ALLOW_FLAT_FALLBACK=1`, which restores the fallback with a warning.
- `woods:incremental` and `woods:refresh` refuse with `Woods::ExtractionConfigChanged` after an extraction setting
  changes, and ask for one full `woods:extract`.
  An index written by 2.1 records no settings, so this check only logs a warning for it.
  The source-reference cache check still refuses it when it holds a class-based unit whose Ruby file is under `app/`
  or `lib/`, as the cache-format upgrade note describes.
- Run a full `woods:extract` after upgrading to index JavaScript modules and
  replace the former dangling `stimulus_controller` edges on components and
  templates. Incremental runs re-resolve those edges only when a module under
  `config.javascript_paths` changes.
- `metadata.methods` gains entries for definitions under conditionals, in blocks and passed to calls such as
  `memoize`, and a `candidate` key on the entries Ruby runs only on one path.
  A reader that treats every entry as a definite method should skip entries that have `candidate`.
  Units in an existing index gain the entries when each is re-extracted; run `woods:extract` to add them all.
- Only if you ran a 2.2 prerelease: `metadata.methods` entries change kind or visibility for always-private
  methods such as `initialize`, for `module_function :name` written after the definitions, and for
  `private_class_method`/`public_class_method`. Woods 2.1 published no method table.
  Run a full `woods:extract` after upgrading: an incremental run rewrites the table only on the units it
  re-extracts with changed content, so unchanged units keep the old entries until then.
- Model unit payloads gain one key, `metadata.origin`; no existing key changes. Run a full `woods:extract` after upgrading: an incremental run adds the field only to the models it re-extracts. Treat a missing `origin` as `unknown`. An impact report whose range crosses the upgrade lists `origin` as a changed, unclassified metadata key on every model. `origin` describes the class, not `file_path`: a reopened gem model reads `gem` with an application `file_path`.
- `woods:notion_sync` writes `Has default` instead of raw column default values.
  Set `config.notion_export_column_defaults = true` to send the values again.
- **Private writer stages in `payloads/`.** A run now builds its payload in `payloads/.stage-<n>-<token>` and renames it to `gen-<n>` when it publishes. Readers, pins and retention only consider `gen-<n>`, as before. A shell or Python reader that lists `payloads/` should ignore entries that do not match `gen-<n>`; follow `generation.json` instead of listing the directory. A run that publishes nothing removes its stage; a stage left by a crashed writer is removed after 24 hours. See [writer stages and lock takeover](docs/INDEX_LAYOUT.md#writer-stages-and-lock-takeover).
- `Woods::PublishedIndex#unit(identifier, type:)` refuses a unit it cannot trust.
  A symlinked type directory or unit file, or a unit body naming another identifier, raises `IOError`.
  An indexed identifier whose unit file is missing raises `Errno::ENOENT`, a `SystemCallError`, not `IOError`.
  A unit file that will not parse raises `JSON::ParserError`.
  The untyped `#unit(identifier)` reads through the identifier map without these checks.
  It returns a unit file reached through a symlink, or a body naming another identifier, as it finds them,
  and raises `Errno::ENOENT` or `JSON::ParserError` unchanged; pass `type:` for the checked read.
  `#units` returns index entries without opening unit files, so it raises only where it reads a unit body:
  an entry with no usable `type` in a directory that holds several types (`graphql/`, `rails_source/`, `routes/`).
  In 2.1 such a unit was served, or silently left out.
  `Woods::PublishedIndex` also raises `CorruptPointerError` for a `generation.json` that exists but is unreadable,
  malformed, or names no valid generation.
  A RuboCop cop, gate script or other reader that should survive a damaged index rescues `IOError`,
  `SystemCallError`, `JSON::ParserError` and `Woods::PublishedIndex::CorruptPointerError`.
  A full `woods:extract` replaces a generation with damaged unit files.
  It does not repair a corrupt `generation.json`: every writer refuses one and asks you to restore it.
  Restore it only from a complete backup of `generation.json` and the `payloads/gen-<n>` it names.
  A saved `generation.json` alone is not enough: a later failed publication can replace the directory it names.
  The order of the `payloads/gen-<n>` directories does not show which generation was published.
  A run that moved its payload into place and then failed to write the pointer leaves an unpublished `gen-<n>`, and
  reports `Could not publish generation for <index> (...); the previous generation remains active`.
  Without such a backup, keep the old output directory as it is, then extract and validate into a fresh one:
  point `config.output_dir` at a new directory and run `woods:extract` and `woods:validate`.
- `woods_status` source freshness now works for an index served from the same checkout under another path. Before, an index whose recorded root was not reachable (an application extracted at one path and read at another) always reported `unknown` with `source_root_unavailable`. The MCP reader now checks `WOODS_SOURCE_ROOT` when it is set. Otherwise, when the recorded root is not a directory, it checks the application that owns the served index directory: the nearest ancestor with `config.ru` or `config/application.rb`, never past the checkout that holds the index. It verifies the captured paths and bytes there. `root_source` has a new value, `re_resolved`. Clients that switch on `root_source` should accept it. A re-resolved root needs an identity tie. When `config/application.rb` was captured, it must still have its captured bytes. Otherwise at least one captured file must. Without the tie, the result stays `unknown` with `source_root_unavailable` and `root_rejected: "no_identity_match"`. The tie is a heuristic: an unrelated tree with an identical application file still ties, and its differences are reported as drift. `checked_root` and `root_source` always say which tree was checked. Results from `woods_status` and `woods:source_status` now also list `scope` (the consumer scopes captured and the declared roots), `exclusions` (skipped directories, hidden entries and the index output) and, when captured, `coverage.application_verified`. History and Git enrichment are unchanged: they read the recorded root, and stay `unknown` when it is unreachable. A recorded root that is reachable is still checked as before.
- Units whose file was renamed inside the history window from older content change `change_frequency` from `new`
  to the count-based value.
  So do units whose file is added inside the window only on a branch off `HEAD`'s first-parent chain (for example a
  recreation discarded by an `ours` merge).
  An incremental run refreshes `metadata.git` only for units it touches; run a full `woods:extract` after
  upgrading to reclassify every unit at once.
- Only if you ran a 2.2 prerelease: `route` now means the route unit type only (#969).
  Woods 2.1 had no `route_file` units, so its `route` already meant route units.
  In a prerelease `route` also matched the `route_file` units that share the `routes/` directory, in `search`
  (`types: ["route"]`), `recent_changes`, the `codebase://type/route` MCP resource,
  `Woods::MCP::IndexReader#list_units(type: 'route')`, `Woods::PublishedIndex#unit(type: 'route')` and
  `#units(type: 'route')`.
  A caller that wanted route files as well should also pass `route_file`; `routes` is not accepted as a type.
  `Woods::PublishedIndex#units` with no type labels every entry with its type, so filtering on `"type"` works there.
  `Woods::MCP::IndexReader#list_units` with no type returns index entries as written, and an older `routes/` entry
  has no `"type"`: ask it for each type instead (`list_units(type: 'route')`, `list_units(type: 'route_file')`).
- `recent_changes` now labels each result with its unit's own type (`route_file`, `gem_source`, `graphql_mutation`)
  instead of its directory name, and accepts those types as filters; `list_units(type:)` and
  `codebase://type/{type}` accept them too.
  `graphql` and `rails_source` stay family aliases and still select every type in their directory.
  To list one type directory whole, whatever types it holds, call `list_units(directory: 'routes')`.
  Older indexes whose `routes/` entries carry no `type` still list correctly; each unit is read to learn its type.
- `recent_changes` selects each row once, even when type selectors repeat or overlap: `types: ['model', 'model']`, `rails_source` together with `gem_source`, or `graphql` together with one of its subtypes. Before, those listed a row twice, and a duplicate could push a distinct change past `limit`. The order of the selectors still orders rows with equal timestamps.
- Model `scopes` entries gain one key, `confidence`; no existing key changes.
  Run a full `woods:extract` after upgrading: an incremental run corrects only the models it re-extracts.
  Until then, a scope span on a model written before the upgrade reads `static`.
- `woods-mcp-start` now refuses an index another checkout of the repository recorded.
  When the checkout containing the index's recorded root (or, without one, the index directory) differs from the
  checkout containing the launcher's working directory, it exits 1 naming both and the remedy.
  Pass `--allow-mismatch` or set `WOODS_MCP_ALLOW_MISMATCH=1` to serve it anyway; either prints a warning.
  An index copied by hand into another worktree is refused there; `woods:seed` rewrites the recorded root instead.
  Two cases still start without a refusal, by design: a launch from outside any checkout, and an index whose
  recorded root cannot be found on this machine and whose own directory is outside any checkout
  (for example a downloaded index in a plain directory).
  Branch differences only warn, and `woods-mcp` itself never refuses.
- The `woods_status` report gains a leading `identity` key, and `instructions` no longer start with
  "Start with woods_status": they lead with the identity line.
- Run one full extraction (`bin/rails woods:extract`) after upgrading.
  The source-reference cache (`source_references.json`) is now format 10; Woods 2.1 wrote format 3.
  Entries below that name formats 4 to 9 describe steps between those two releases.
  The cache also records the caller policy (`source_reference_callers`) that produced its edges.
  On first use, `woods:incremental`, `woods:refresh` and the watch daemon refuse a cache of any earlier format when
  the index holds a model, controller, service or other class-based unit whose Ruby file is under `app/` or `lib/`.
  The refusal reads `Source-reference baseline is missing or incompatible. Run bin/rails woods:extract once for a
  full extraction; the previous published generation remains active. woods:validate reports incremental readiness.`
  An index without such a unit runs on with an empty cache baseline.
  A cache written under a different caller policy is refused later in the run, with
  `Source-reference baseline needs a full extraction (source_reference_callers changed).
  Run bin/rails woods:extract; the previous published generation remains active.`
  Neither run rebuilds the cache, and the previously published generation stays active until the full extraction
  finishes.
  `woods:validate` reads only the files on disk: for an index 2.1 wrote it prints `Incremental: build mismatch (...)`,
  and for another unusable cache `Incremental: needs full extraction (...)`.
  It does not compare the live `source_reference_callers`, so after changing that setting it can still print
  `Incremental: ready` while the run refuses.
- State machine `metadata.callbacks`, one raw DSL line per callback, is deprecated in favour of
  `metadata.transition_callbacks` and will be removed no earlier than Woods 2.3.
  Run a full `woods:extract` after upgrading to publish job resilience facts, model callback `on:` scopes and
  structured transition callbacks in retained units.
- `incremental_blast_radius_depth` now defaults to `:structural` instead of `nil`.
  An incremental run follows inheritance, include and extend edges to any depth and every other edge one hop,
  so it re-derives fewer units than the unbounded closure 2.1 used.
  A host whose class hierarchy the graph does not record as inheritance edges can keep the previous behaviour with
  `config.incremental_blast_radius_depth = nil`.
  No re-extraction is needed.
- `woods:incremental` and `woods:refresh` now refuse an index whose full extraction recorded an unreadable
  database schema, and `woods:seed` refuses it as a seed. Prepare the database (`bin/rails db:prepare`) and run
  one full `woods:extract`. They also refuse a run that would rewrite models, table units or view units while
  the database cannot be read, instead of publishing those units without columns; edits that touch none of
  them still go through. A watch daemon reports such cycles as failed until the database is ready (and, over an
  unreadable index, until a full run). Indexes written before this release have no `schema_readability` record
  and are not refused for it.
- Only if you ran a 2.2 prerelease: `woods_status`'s `worktrees` section is now a summary object rather than an
  array of per-checkout entries. Woods 2.1 had no `worktrees` section.
  A client that read `root`, `state`, `generation`, `git_branch`, `git_sha` or `watch` from each entry passes
  `worktrees: "list"` to get the previous array unchanged.

### Documentation

- Update the independent Woods plugin to 2.3.72 with tagged 2.1 guidance, a full extraction baseline for upgrades, and explicit version checks for the newly released capabilities. Preserve the base workflow floor and the 2.0.1/1.6.4 Console compatibility guidance; installing the plugin does not upgrade the gem.
- Add [Compatibility](docs/COMPATIBILITY.md), the written promise behind the version number.
  Configuration, environment variables, rake tasks, executables, generators, MCP tool names and parameters,
  the Ruby entry points and the index envelope stay stable within a major release.
  Index metadata, edge kinds, tool output and defaults may change in a minor release, with an upgrade note when a
  caller would notice, and a refusal that prevents a wrong answer must name its remedy.
  Deprecated surfaces keep working until the next major release.
  The page replaces the shorter compatibility section of the published index layout.
- The Docker guide now says that the Puma watcher mode works inside the application container,
  that the watcher already polls inside a container or without the `listen` gem,
  and how to read which backend it chose from its startup log before setting `WOODS_WATCH_POLL=1`.
- The watch guide's `WOODS_WATCH_POLL` row and backend table now state the container polling default,
  and the automatic-maintenance page says the watcher builds the first index, with `woods:extract` as the manual path.
- The README, Getting started, Agent setup, Agent guide, Docker setup, Internals and Why Woods guides now give the
  Index Server's current counts: 32 schemas, 16 registered in the packaged default (`path` is the sixteenth).
  They said 31 and 15.
  The Docker guide also says that `woods-mcp-start` works in its container commands, and names the current
  missing-path error in place of the 1.x "No manifest.json".
- The installed gem's `AGENT_GUIDE.md`, `MCP_SERVERS.md` and `PUBLISHED_INDEX.md` no longer link to the Impact report contract by a relative path the gem does not ship, and `EVALUATION.md` no longer links that way to the Writebook task capture. Each now links to the file at a pinned commit on GitHub and says it lives in the source checkout only, so an older installed guide keeps pointing at the contract version it shipped with. The capture's link pins the commit that retains it; the Woods revision the attempts ran on is still named separately.
- Bring extractor prose up to date: validators no longer need an ActiveModel
  base, the view layer includes HAML and jbuilder, route and event triggers
  list every path that re-runs them, and the PORO extractor's `app/` sweep is
  named where the extractor is listed.
- Clarify that incremental families skipped after their relevant facts compare equal retain their prior source identities even when their published units equal a full extraction.
- The README and Getting started now lead with the watcher: install, set up the watcher for your development startup
  with `bin/rails generate woods:watch` (`puma`, `procfile` or `external` mode), start the app, and the watcher builds
  the first index by itself.
  A manual `bin/rails woods:extract` stays documented for apps without a watcher and for CI.
  The README's "check installed capabilities" is now a plain check: `bin/rails generate woods:watch --help`.
  The watch guide no longer says a new worktree needs an index before its daemon can run.

### Added

- Extract application-owned `abstract_class = true` ActiveRecord models (such as `ApplicationRecord`) with
  `metadata.abstract_class = true` and subclass `:inheritance` edges without table introspection, and publish active
  `namespace_only` Ruby files in `dependency_graph.json`'s `namespace_files` map.
- Controller and mailer units now record `metadata.action_facts` (W-7, #757): for each action, the instance variables its body and its applicable before/around filters assign (attributed to the method and file), the params it reads (permitted-params calls marked `permitted: true`), what it renders (template, partial with locals, format, head, or the implicit template), where it redirects and the `respond_to` formats, each with its line. Read from the syntax tree, so comments and strings never contribute. Additive: `actions` stays a list of names.
- `config.precompute_flows = :best_effort` (W-14, #764). The run publishes every flow that assembles and does not abort. An action whose flow fails to assemble is left out of `flows/flow_index.json` and of the controller's `flow_paths`, and is recorded under `flow_failures` in `skipped_files.json` with `entry_point`, `controller`, `action`, `reason: flow_assembly_error` and `error`. Full and incremental runs record the same failures. `true` keeps its fail-closed contract and `false` stays the default. `precompute_flows` now rejects values other than `true`, `false` and `:best_effort`.
- `Woods::MCP::IndexReader#flow_failures` returns the pinned generation's best-effort flow failures (W-14) for readers such as Woods Map. It is empty when there are none or when the generation predates `skipped_files.json`.
- Index the Ruby an application boots, seeds and builds from as `configuration` units (#678). On top of `config/initializers` and `config/environments`, the configuration extractor now covers `config/boot.rb` (`config_type` `boot`), `config/environment.rb` (`environment`), `config/importmap.rb` (`importmap`), `config/deploy.rb` and `config/deploy/**` (`deploy`), `db/seeds.rb` and `db/seeds/**` (`seeds`), and the root `Gemfile` (`gemfile`, with its declarations in `metadata.gems`) and `Rakefile` (`rakefile`). `config/routes.rb` stays with the route extractor and `config/application.rb` with the behavioral profile. Other Ruby directly under `config/` is not indexed.
- `CachingExtractor` records calls on cache stores a Ruby file obtains itself, not only `Rails.cache`. A store expression is `X.cache_store(...)`, `ActiveSupport::Cache.lookup_store(...)`, `ActiveSupport::Cache::*Store.new(...)`, or an `||`/`or` fallback with a store on either side (`@store = store || Connection.cache_store(namespace: ...)`). A receiver counts as a store when it is a variable or constant assigned from one, a method that returns one, an `attr_reader`/`attr_accessor` of a bound instance variable, a forwarder or alias of such a method, or a store expression chained directly. Its `read`, `write`, `fetch`, `delete`, and `exist?` calls appear in `cache_calls` with key, TTL, and options like `Rails.cache` calls, plus `store` (the receiver at the call site) and `store_origin` (the store expression it was first bound from), and count as low-level caching. A file whose only cache use is such a store is now a caching unit.
- Model callbacks gain an `analysis_status` of `analyzed`, `unsupported` or `source_unavailable`, so an empty `side_effects` no longer reads the same whether the method was scanned or could not be. Existing keys are unchanged.
- Model callback entries carry `declaration: {line, end_line}`, the range of the single literal-symbol macro call that declares them in the published `source_code` (inlined concern blocks included), so a reader can tie a changed line to the lifecycle step it declares (#817). Procs, framework callbacks and ambiguous or metaprogrammed declarations have none.
- Model callbacks, mailer callbacks and controller filters (the unit's `filters` and each action chunk's) carry an `origin` beside `analysis_status`: `app` (defined under `Rails.root`, concerns included), `framework` (a Rails gem), `gem` (any other bundled gem or the standard library) or `unknown` (no source: a native method, a string filter, a method the class does not define). `analysis_status` says whether a body could be read; `origin` says who wrote it, so an application proc and a framework autosave callback no longer read alike. A symbol filter is placed by the owner of the method it names, a proc by its source location; nothing is called. Existing keys are unchanged; re-extract to publish the field.
- `woods-mcp-start --checkout` (`WOODS_MCP_CHECKOUT=1`) takes no index path: it serves `tmp/woods`, or
  `WOODS_OUTPUT`, in the checkout it is started in, so a linked worktree serves its own index and a project
  configuration needs no absolute path.
  `--await-index` (`WOODS_MCP_AWAIT_INDEX=1`, also on `woods-mcp`) starts the server before an index exists:
  it completes the handshake with the usual tools, `woods_status` reports `index.state: "awaiting_index"` (and the
  `started_at`, `command` and `state` of a `.bootstrap.json` a launcher wrote), every other tool answers a
  retryable `building` result, and the first published generation is served on the next call, with no restart.
  Each generation it serves is checked against the client's checkout and refused on a mismatch, as a strict launch
  is; a damaged marker is `corrupt_artifact`; `woods_status.restart_recommended` names snapshot tools or semantic
  retrieval that only a restart adds.
  `--client-root` (`WOODS_MCP_CLIENT_ROOT`) compares the index with the client session's checkout instead of the
  launcher's directory. `--client-root-map HOST=CONTAINER` (repeatable, `WOODS_MCP_CLIENT_ROOT_MAP`) describes a
  bind mount, so a launcher inside a shared container reads the session's checkout through it and refuses a session
  in another worktree, or in one no mount covers. A map exported in the environment of a launch that gives no client
  root is ignored with one warning; the flag without a client root is a usage error. `woods-mcp --await-index`
  needs an index path.
  When either checkout cannot be determined, the instructions and the new `woods_status.identity.warnings` now
  carry one `WARNING:` line; these launches used to start silently.
  Without the new flags, every launch starts or is refused exactly as before.
- The commit table records each listed file's `additions`, `deletions` and `hunks` (`[{old: [start, length], new: [start, length]}]`, git `-U0` style in the commit's own coordinates) with `hunks_truncated` (#804). A second patch walk over only the table's commits supplies them. `git_commit_table_line_stats` (default true) turns it off, and `git_commit_table_hunk_budget` (default 50000; at most 100 per file) bounds the hunks. Both settings are recorded in the table and decide its content, so incremental runs stay equivalent to a full run. Binary files have null counts.
- Change impact reports give each modified unit whose source moved a bounded `source_changes`: changed line ranges in each endpoint's annotated `source_code`, added and removed line counts, and `coverage` (`complete`, `truncated`, `too_large`; new budget `max_source_hunks`) (#802). `Woods::Impact::UnitDiff.compare(index_dir, unit:, from:, to:)` returns one unit's unified diff with context and both endpoints' line numbers, plus the facets, categories and metadata keys the report would record for it. Readers such as Woods Map draw diffs without comparing payloads themselves.
- A component constructed outside a render call is a dependency (LOS-123). `Wrapper.new(primary: Kit::Button.new(label: "x"))`, a component passed as a constant, returned, kept as a hash value or tested with `is_a?` now links the caller to that component with a `code_reference` edge, verified by the constant-reference pass. Components are callers of components by default (`source_reference_callers`), and the pass adds no `code_reference` beside a `render` or `slot` edge to the same component, from a component or a controller, so a rendered component is linked once. Every occurrence stays a `metadata.references` span. On the field-test application, 57 of 96 constant-form callers of a UI-kit button had no edge.
- Index YAML configuration and application data files as `config_file` units (#678). Every file under `config.config_file_paths` (default `config/*.yml`, `config/**/*.yml` and `app/data/**/*.yml`, never `config/locales`) becomes one unit identified by its root-relative path, with its top-level keys, environment sections, per-environment keys, dotted key paths, ERB use and the environment variables the ERB names. The file's text is never published: `source_code` is an outline of key paths, so comments and values stay out of the index. `config.config_file_values = true` opts in to leaf values, and a value under a credential-named key, a credential-shaped value and ERB source are still replaced by a marker. A key shaped like a credential is redacted in either mode. Secret-bearing files (`credentials*`, `secrets*`, `*.enc`, `*.key`, anything under `config/credentials/`) are never opened, whatever the globs say. ERB is never evaluated and YAML is read as a syntax tree.
- `docs/CONSOLE_MCP_SETUP.md` keeps a "Turning the Console off" section for applications on Woods 2.1.x and 1.6.x,
  and routes Woods 2.2.0 and later to `docs/CONSOLE_REMOVED.md`.
  It covers the switch, the MCP client entry, a hand-written Rack mount, the token, the launcher file and processes,
  ends with the 2.1.x/1.6.x disabled check, and lists what differs on Woods 1.6.x.
  A new plugin skill, `woods-console-disable` (plugin 2.3.94), finds each of those places in an application.
  It routes Woods 2.2.0+ cleanup through `docs/CONSOLE_REMOVED.md` (verifying the one-line removal diagnostic and
  exit 1) and supports turning off and verifying the Console on Woods 2.1.x and 1.6.x.
  It shows the plan, asks before each edit, never deletes a file, never prints a token value and leaves the Index
  Server entry alone.
  It opens only Ruby configuration files and removes MCP client entries from plain JSON by key; every other change,
  the token always among them, is a manual step for the user.
  It removes an HTTP client entry only for the complete confirmed Console URL (scheme, host, port and exact configured
  path), keeping other applications' entries and asking about ambiguous or prefix paths.
- Extract top-level constant assignment files (#672). A swept or `app/models` file with no class or module body, such as `EmailPattern = /.../` or `Gateway::Billing::Countries = %w[...].freeze`, now yields one `poro` unit per assignment it canonically owns, with `metadata.ruby_kind: "constant"` and `metadata.value_kind` (`regexp`, `array`, `hash`, `string`, `symbol`, `number`, `range`, `boolean`, `nil`, or `expression`) read from the syntax. Module aliases and constants another file owns are skipped. `ActionController::Metal` subclasses are no longer emitted by the sweep.
- Publish optional syntactic method selectors on verified constant-receiver
  reference spans while preserving their original byte coordinates and typed
  targets. This evidence does not verify method existence, dispatch or definition
  ownership. The internal reference cache advances to format 6; run one full
  extraction before resuming incremental extraction or targeted refresh.
- Link literal registries to indexed implementations and mark potential dynamic dispatchers and webhook/event handlers.
  Run one full extraction to establish the upgraded reference cache before resuming incremental writes.
- Every application unit now records `metadata.container` (W-9, #759), and its graph node records the container `kind`. The kind is `web`, `jobs`, `database`, `shared` or `tasks`. Jobs also carry their `queue`. A job has an `adapter` only when it does not use the application's: a class-level `queue_adapter` override, which is now also recorded as `metadata.queue_adapter`, or a native Sidekiq worker. Mailers carry their `delivery` method, and models and tables their `database`. Framework, test, documentation and configuration units carry no container. The value depends only on the unit's type and metadata, so full and incremental runs publish the same container. See [Container attribution](docs/EXTRACTOR_REFERENCE.md#container-attribution).
- Controller units now record `metadata.parent_class`, the runtime superclass name: `ApplicationController` for most controllers, `ActionController::Metal` for a Metal controller, or the gem class a controller inherits from.
- Add a `database_table` unit for every table in the live schema, across all
  connected databases, read from the connection rather than from
  `db/schema.rb`. Each unit records columns, indexes, foreign keys, the
  primary key, the database, and the owning model. A table no model owns
  (a legacy table, another application's table, a join or backup table) is
  flagged `model_less` and listed under `unmodelled_tables` in
  `graph_analysis.json`. Identifiers are `table:<name>`, or
  `table:<database>.<name>` with more than one database. Models gain a
  `via: :table` edge to their table and foreign keys become table-to-table
  `via: :foreign_key` edges. Table units take no part in PageRank or the hub,
  orphan and dead-end lists. A schema change applied with no file change
  needs a full extraction. The Rails 6.0 database-name fallback (no
  `connection_db_config`) is untested in CI.
- `dependents` takes an optional `families:` selector and reports detailed categories. Every row but the root now also carries `category`, one of `application_code`, `rake_tasks`, `test_files`, `factories`, `schema_objects`, `migrations`, `documentation`, `agent_instructions` or `other`, each inside one of the five families, and `dependent_counts.categories` counts them over the whole traversal; the five family fields and the headline keep their meaning. A `doc` is `agent_instructions` when its path or a published alias path is an `AGENTS.md`, `CLAUDE.md`, `CLAUDE.local.md`, `GEMINI.md` or `SKILL.md` file, lies under `.claude/` or `.github/instructions/`, or is `.github/copilot-instructions.md`; its text is never read. `families:` takes family or category names and lists only matching rows, chosen after the walk: unlike `types` it never prunes the traversal, so a selected row reached through an unselected one is still listed, marked `reached_through_hidden`, and `deps` keep only edges between listed rows (`hidden_deps` counts the rest). Paging applies to the selected rows. `dependent_counts` still covers every traversed row; the new `selection.counts` covers the selected ones, with lower bounds after a budget cutoff. With `explain`, unselected ancestors stay as context witnesses marked `selection: "not_selected"`. An empty or unknown selector is refused. Without `families:` the rows, their order and every existing field are unchanged.
- The Index MCP server has an always-on `diagram` tool, and `woods:diagram[kind,identifier]` prints the same text (#826). It answers with Mermaid text for one unit, built on demand from the pinned published generation and cached per generation; nothing is computed at extraction.
  - **Kinds:** `neighbourhood` (typed edges as a flowchart), `schema` (a model's table and associations as an ER diagram), `lifecycle` (a model event's callback chain as a sequence diagram) and `impact` (the change impact report's flowchart for the unit as a planned change).
  - **Depth:** each kind defines its own. Neighbourhood graph hops 1–3 (default 1), schema association hops 1–3 (default 1), lifecycle 0–2 (0 is the event's own chain; 1 and 2 follow its `perform_later` and `deliver_later` hops into the jobs and mailers they reach, from flow data assembled over the published units) and impact reverse hops 0–10 (default 2).
  - **Budgets:** 150 units, 40 tables, 150 participants and messages, and the impact renderer's 60 nodes and 120 edges. A diagram over its budget is refused with its size (`over_budget`), never truncated. A depth outside its kind's range is `invalid_params`.
  - **GitHub:** every text parses with the Mermaid GitHub renders (11.16.1). `spec/diagrams/github_mermaid_spec.rb` checks this in CI with that build, vendored for the spec only.
  - `Woods::Diagrams` builds the text, and Woods Map's Graph, Schema and Lifecycle panels can draw from it. The neighbourhood, schema at depth 1 and lifecycle at depth 0 are the map's texts, byte for byte.
  - `Woods::Impact::Renderers.mermaid_renderer` and `Mermaid#truncated?` let a caller tell when the impact flowchart was cut at its display budget.
  - The Index Server defines 31 schemas; 15 register in the packaged default.
- Index project documentation as `doc` units (#676). Markdown under `config.documentation_paths` (default `README.md`, `docs/**/*.md`, `doc/**/*.md`, `CLAUDE.md`, `AGENTS.md`, `.claude/rules/**/*.md`, `.claude/skills/**/*.md`, `.github/**/*.md`, minus `config.documentation_exclude`) becomes one unit per file with its title, heading outline, front matter, links and word count, chunked by heading section so retrieval returns the relevant section. Inline code and code fence mentions that name an indexed unit (a constant, a file path, a rake task, a route) become `documents` edges, and relative links between documents become `doc_link` edges, so `dependents` on a unit lists the documents that mention it. Mentions that name nothing are recorded as unresolved and produce no edge. A symlink to another indexed document is recorded as that document's alias (`metadata.aliases`) instead of a second unit. Resolution runs after every extractor in full and incremental runs, so an unchanged document follows its targets as they appear and disappear.
  Documentation units take no part in PageRank, the incremental blast radius or `graph_analysis.json`.
  Retrieval includes them by default; `config.retrieve_documentation = false` or `WOODS_RETRIEVE_DOCUMENTATION=0`
  excludes them unless a caller asks for `types: ["doc"]`.
  Published source is redacted with the credential scanner's shapes and the URL-userinfo pass used for configuration
  source, best effort.
  Source capture and the watch daemon now walk `.claude/rules`, `.claude/skills` and `.github`.
  `documentation_paths` and `documentation_exclude` join the extraction configuration fingerprint, so changing either
  refuses incremental runs until one full extraction.
  Run a full extraction after upgrading: the dispatch rules changed, and incremental runs refuse the old baseline.
- `path` and `dependencies`/`dependents` with `explain: true` say how Woods knows each edge: `reflected` (Rails
  reported the relationship), `verified` (source text resolved against the running application), `static` (a
  source-text match nothing checked) or `unknown`. A `path` answer names its weakest hop in one `Evidence:` line and
  marks only the hops weaker than `reflected`; each explained edge gains an `evidence` attribute, classified by the
  type of the edge's own source unit. The class is read from a catalog in the gem (`Woods::EdgeEvidence`) keyed by
  source unit type and `via`, so extraction output, the graph file and `graph_sha` are unchanged and an existing
  index needs no re-extraction. A pair two mechanisms produce takes the weaker class and reads `at least`. No
  class means the code path executes.
- Configured `event_patterns` can name the event with a `(?<name>...)` capture
  and record a `(?<scope>...)` capture. Event units from configured patterns
  also carry `metadata.scopes` and `metadata.sub_events`, filled from that
  capture and from `scope:` / `event:` literals passed to the matched call,
  directly, in a hash literal, or one level inside a `merge`-family argument.
  The identifier stays the event name. A pattern with named groups but no
  `(?<name>...)` raises `Woods::ConfigurationError` at configure time. Apps
  without `event_patterns` are unchanged.
- Incremental runs now re-run `EventExtractor` when a `.rb` file under any
  `config.event_paths` root changes, not only under `app/`. With
  `event_paths = %w[app lib]`, adding or removing a publisher in a `lib/` file
  no longer needs a full extraction. The source-capture rules fingerprint
  includes the configured roots. Changing the `event_paths` value itself still
  needs one full extraction.
- Add `config.event_paths` (default `%w[app]`) to choose the directories
  `EventExtractor` scans, so an application whose event wrapper or listeners
  live in `lib/` can add `lib`. The setter validates a non-empty list of
  relative paths at assignment and raises `Woods::ConfigurationError`
  otherwise. Changing the value itself needs one full extraction.
- Add `config.event_patterns` so `EventExtractor` recognizes an application's
  own event wrapper (for example `Ledger.emit(:checkout_completed)`) alongside
  ActiveSupport::Notifications and Wisper. Each entry names a `role`
  (`:publisher` or `:subscriber`), a `pattern` whose first capture group is the
  event name, and a `system` label. Invalid entries raise
  `Woods::ConfigurationError` at configure time. The label lands in
  `metadata.pattern` and a new `metadata.systems` list, never in the
  identifier. Without the option, event units are unchanged. Changing
  `event_patterns` needs a full extraction.
- Link feature, system and request tests to the routes they navigate: `visit`, `get`, `post`, `put`, `patch`, `delete` and `head` with a route helper or a literal path become `exercises_route` edges to route units, resolved from the live route set, and `routes_exercised` metadata.
  A `type: :request` declared on the first example group now sets `test_type`.
- External services the application calls (#814). The Gemfile configuration unit records `metadata.external_services`: each catalogued service whose client gem is declared for runtime, such as Stripe, Amazon S3, Twilio or Sentry, with its category and gems. A unit whose source calls through a client constant (`Stripe::Charge.create`, `Aws::S3::Client.new`) gains an `external_service` dependency to that service (`via: service_call`), so `dependents` of the service lists its callers. Unknown gems and generic HTTP clients publish nothing. No URL or credential is read. See [External services](docs/EXTRACTOR_REFERENCE.md#external-services).
- Add `config.external_table_consumers` and
  `config.external_table_consumers_path` to declare other applications that
  read or write this database's tables, as plain data (`{ "storefront" =>
  %w[products orders] }` for reads, `{ "public-site" => { reads: [...],
  writes: [...] } }` for both, or a YAML file of the same shape). Each
  declared application becomes an `external_consumer` unit with
  `via: :reads_table` and `via: :writes_table` edges to the table units, so
  `dependents` of a table lists it. Both settings are
  validated at assignment and raise `Woods::ConfigurationError` otherwise.
  An incremental run follows the declared file; a change to the setting
  itself needs a full extraction.
- Record each extractor family's wall time during full, incremental and refresh runs, publish it in the generation manifest as `extractor_timings` (absent when nothing was timed), and end `woods:extract`, `woods:incremental` and `woods:refresh` with one sorted summary line naming the slowest families, so a slow field run says which family pays without a profiler (LOS-130).
- Lines that reach a reader now carry the file's own line beside the annotated one. Method table entries, callback and filter `declaration` sites and test examples gain `file_line`/`file_end_line`, and reference spans in the unit's own file gain `file_line`. `line` counts lines of the published `source_code`, which includes Woods' headers and inlined concern blocks, so it was offset from the file an agent opens: by the header length, and by hundreds of lines below an inlined concern. A definition inside an inlined concern block reports the line in the concern's own file, with `file_unit` naming that concern. A line Woods added, a line of a library unit's secondary contributor file (see `source_contributors`), or a line of a unit whose placement in its file was not proven (such as a nested class published on its own) reports a null `file_line`. `docs/INDEX_LAYOUT.md` describes both line systems. Markdown `lookup` output prints the file lines first and labels the annotated ones as published source lines.
- Controller `metadata.filters` and mailer `metadata.callbacks` entries now carry resolved applicability (W-8, #758): `applies_to`, the admitted actions the runtime `only`/`except` scopes let the filter run on (inherited, concern-supplied and `skip_before_action`-narrowed filters included); `applicability`, `resolved` or `conditional` when an `if:`/`unless:` condition Woods does not evaluate also decides it; and `owner`, the class or concern that declared it. The declared `only`/`except`/`if`/`unless` fields are unchanged. On Rails 6.0, `only`/`except` are now read from the framework's scope procs instead of appearing as an `if:`/`unless:` proc label. Impact reports compare the new fields only when both generations carry them. Run a full extraction to populate retained indexes.
- Controller filter entries carry `declaration: {line, end_line}` in published `source_code` coordinates, like model callbacks (#817), for filters the controller's own source declares (#820).
- Impact report `changed` records (and `Woods::Impact::UnitDiff.compare`) name the columns that moved, `column_changes: {added, removed, modified}`, when a modified unit's `columns` metadata moved (#821).
- Flows continue through mail deliveries: `MailingListMailer.new_post(user).deliver_later` (or `deliver_now`, `deliver`) in a traced method expands into `MailingListMailer#new_post`, and the operation names it as `mailer_action`. Before, the `Mailer.action` receiver never resolved, so a job's flow stopped at the delivery. Only an indexed mailer is followed.
- Publish foreign-key referential actions on `database_table` units. Each `foreign_keys` entry carries `on_delete` and `on_update` as lowercase strings, or `null` when none was declared. An adapter whose foreign key definitions do not report them leaves the keys out rather than guessing a default.
- Index job classes a class macro generates with `Class.new` and `const_set` (for example `Widget::SyncNowWorker` from `async_method :sync_now`). The job unit points at the line that calls the generator, holds only the declaring line(s), and carries `metadata.generated` and `metadata.generated_by`; configuration and the perform signature come from the runtime class. Enqueue edges to these classes no longer dangle. A class bound by a generator outside the application still gets no unit.
- Add persistent generation retention pins through `woods:pin[N]` and `woods:unpin[N]`, with pin status in `woods:stats`. Pins survive process restarts, remain outside immutable payloads, and serialize with pruning while retaining active-reader protection.
- `rails generate woods:install` prints an Index Server entry for `.mcp.json` that names no absolute path and no
  `cwd`, so one committed file works in every checkout and worktree on every machine. It runs
  `bundle exec woods-mcp-start --checkout --await-index` through `sh`, after changing into `CLAUDE_PROJECT_DIR` when
  the client sets it, and into the application directory for an application below its checkout root (Bundler looks
  for the Gemfile up from the working directory, never down). It writes every variable as `$NAME`, never `${NAME}`,
  which Claude Code rewrites from its own environment. A configured `output_dir` inside the checkout becomes the
  entry's `WOODS_OUTPUT`; one outside it cannot be served by `--checkout`, and the generator says so.
  `--mcp-config` adds it to `.mcp.json` at the application root, keeping every other server, and never
  replaces an existing `woods` entry, a file that is not a JSON object, or one `woods-agent-config` manages: it says
  so and prints the entry instead. `--mcp-service <service>` gives the container form, which runs
  `docker compose exec` with the session directory as `--client-root` and passes a developer-exported
  `WOODS_MCP_CLIENT_ROOT_MAP` through. An application below its checkout root gets a relative `WOODS_OUTPUT`.
  The container entry passes no `-w`: the service's `working_dir` must be the application root, in a mount of the
  whole checkout. A `.mcp.json` that cannot be read is skipped with the reason, and an `output_dir` inside the
  checkout is followed when the application is reached through a symlink.
- `woods-agent-config setup --scope project` writes the same checkout-aware entry, from one shared builder, for a
  new installation inside a git checkout: no absolute path, no `cwd` and no `BUNDLE_GEMFILE` (Bundler finds the
  Gemfile from the project directory). `--entry-form relative|absolute` chooses explicitly; the plan summary names
  `entry_form` and the receipt records it. An existing installation keeps its form (a receipt without one counts
  as absolute): `setup --entry-form relative` over it refuses, and `update --entry-form relative` migrates it. User
  scope, and a root outside any git checkout, stay absolute. Preflight checks that the installed Woods accepts
  `--checkout --await-index` and that a git checkout contains the root where the server runs.
  Setup in another checkout of a committed relative entry adopts it, byte-identical to what it would write, and
  writes only that checkout's own receipt (`"adopted": true`); a different or absolute unowned entry is still
  refused. The plan's `notes` say what the tool does not do itself: keep the receipt out of version control, and for
  Compose, run the service with the application root as its `working_dir` and pin the project name for worktrees.
  For a relative Compose entry the preflight runs the same `docker compose exec` as the entry, with no `-w`, and
  setup refuses a service whose working directory is not the `--container-root` application, or where Bundler
  resolves another application, naming both; a `BUNDLE_BIN` binstub that fixes the Gemfile no longer hides a wrong
  working directory. The `.gitignore` note names lines covering the receipt and the lock files apply keeps.
- Index Rails generators and report their templates (#678). `lib/generators/**` is no longer excluded from the lib extractor: a class inheriting from `Rails::Generators::Base` or `Rails::Generators::NamedBase` is a `lib` unit with `metadata.kind` set to `generator`, and other Ruby there is an ordinary lib unit. Generator templates (`generators/**/templates/**/*.rb`), which are ERB with a Ruby extension, are never extracted and appear in `skipped_files.json` with the reason `template`.
- Each generation can now publish a commit table, `git_commits.json` (W-3, #753): every HEAD-reachable commit in a bounded window that touched an indexed path, newest first, with full sha, parents, author, committer date, subject (`message`), the rest of the message (`description`) and the files it touched with their status, plus a `paths` index from each indexed path to its commits, from which co-change is answered. The window and bounds are configurable (`git_commit_table_days`, default 365; `git_commit_table_limit`, default 5000 commits, with `truncated` when exceeded; `git_commit_table_files_limit`, default 100 files per commit, with `files_omitted`). Full runs write it; incremental and refresh runs keep it when its head, window, bounds and indexed-path digest are unchanged and rebuild it whole otherwise, so both publish the same table. It is absent, not empty, when the application has no readable git history. `Woods::PublishedIndex#git_commits` reads it (`commits_for`, `co_changes`, `commit` by short sha). `git_recent_commits` (default 5) raises the per-unit `metadata.git.recent_commits` count.
- Each published generation records a bounded `git_enrichment` summary in its manifest: `available`, `degraded` or `unavailable` with a stable reason (`head_unresolvable`, `no_repository`, `shallow_repository`, `history_read_failed` and others), coverage counted per typed unit (eligible units with facts, units whose history was unavailable, expected exclusions), and how many facts this run refreshed versus retained from an earlier capture. `woods_status` (`index.git_enrichment`), `woods:extract`, `woods:incremental` and `woods:stats` report it; a manifest written before the summary reports `unknown`. A zero-commit file counts as facts, and a source archive without Git still publishes normally. Refs #661.
- The MCP `graph_analysis` tool now serves the `unresolvable_routes` section: `analysis: "unresolvable_routes"` is accepted, `analysis: "all"` pages and renders it, and the markdown and plain renderers print each entry as the route, its `Controller#action` target and the reason.
- Graph nodes summarise each unit's unresolved renders (`unresolved_render_count`) and the actions its action facts cover (`fact_actions`), with `node_facts` naming the summaries the writer publishes. `PublishedIndex#units_with(:unresolved_renders | :action_facts)` answers from them without opening units, or nil for an older generation (#837).
- Record the mutation a GraphQL field is wired to. `field :ship_widget, mutation: Mutations::ShipWidget` now yields a `field_resolver` edge to the `graphql_mutation` unit, as `resolver:` already does for resolvers.
- **Client GraphQL operation documents are indexed (#675).** A new `graphql_operation`
  unit type covers `.graphql` / `.gql` files under `config.graphql_document_paths`
  (default `app/javascript/**/*.{graphql,gql}` and `app/frontend/**/*.{graphql,gql}`):
  one unit per named operation and per fragment, identified as `gql:<Name>`. Each
  unit carries edges to the resolver, mutation and type units it selects
  (`root_field`, `type_reference`) and to the fragments it spreads
  (`fragment_spread`), so `dependents` of a mutation or type lists the client
  documents that use it. Selections the schema no longer has are recorded in
  `metadata.unknown_fields`, never as edges. Documents are parsed with the
  graphql gem when the host loads it; without it the family is skipped with a
  logged note and every document is listed in `skipped_files.json` as
  `graphql_unavailable`. A schema dump (`schema.graphql`) or an unparseable
  document is listed there too (`schema_definitions`, `parse_error`). Incremental runs and the watch daemon re-run the family on a
  document change and on any `.rb` change under `app/graphql`. The dispatch rule
  fingerprint changes, so run one full extraction after upgrading.
- Extract `.haml` templates under `app/views` as `view_template` units with
  partial, instance-variable, helper, controller, and navigation metadata.
  Scans follow HAML's comma-continued multi-line Ruby, skip silent-comment
  bodies, and read only the `#{...}` interpolations of non-Ruby filter bodies
  (`:javascript`, `:plain`, `:css`, ...). No HAML gem is loaded at extraction
  time.
- View templates (ERB, HAML, jbuilder), Phlex components, view components,
  mailers and controllers now carry `helper_call` edges to the application
  helper modules whose methods they call, and `helper_method` edges to the
  controller or mailer that declares a called name with `helper_method`. A
  helper module mixed into every view by Rails had no incoming edge before.
  `metadata.helper_calls` lists the called names per module;
  `metadata.ambiguous_helper_calls` records a name more than one module
  defines when the runtime cannot say which one Rails resolves;
  `metadata.helper_methods` on a controller or mailer lists the names it
  declares. The catalog is read from `app/helpers` with Prism and
  cross-checked against the runtime (`helper` mixins, dynamic definitions,
  `helper_method`). Only catalog names match: Rails built-ins and partial
  locals never produce an edge. Incremental extraction re-runs the five
  consumers when a helper source changes.
- The view engine protocol gains an optional `scan_method_calls` operation,
  implemented for ERB, HAML and jbuilder.
- Add `WOODS_HOOK_CONTEXT_DEADLINE_MS` (integer 100–5000, default 850) so a host where the context helper's startup needs more headroom can raise the plugin hook's private deadline; the helper's inner deadline follows at three quarters of it. The hook spec now drives the helper with the client shell's environment.
- A not-found answer from `lookup`, `dependents`, `dependencies`, `trace_flow` and `diagram` now names the units the caller most likely meant ("Did you mean: Billing::Subscription (model)?"), and carries them as `suggestions` (`{identifier, type}`, at most five) in the error metadata or traversal payload. Matched from the per-type index entries: the same name under a namespace or another unit type, a different case, the owner of a `Class#method` reference, the units published from a file path, and misspellings.
- Add pre-change impact reports for exact typed units and bounded risk evidence
  from published graph analysis and captured metadata. Incomplete retry policy,
  ambiguous graph bindings and unsupported instance-variable mismatch analysis remain explicit unknowns.
- Add bounded typed reverse propagation and retained flow evidence to impact
  range reports, with generation-bound witnesses, filters, published PageRank,
  explicit unknowns and work budgets. Focus, risks, renderers and wiring remain deferred.
- Add the first W-12 impact core: retained generation/SHA/now resolution, typed
  payload range comparison, immutable versioned JSON and explicit unknowns.
  Propagation, risk analysis, renderers, tasks, MCP and saved reports remain deferred.
- Add generation-bound related table, template and heuristic test evidence to impact reports, using retained typed references and shared graph budgets with explicit partial coverage.
- Add deterministic bounded Markdown and Mermaid renderers for versioned impact
  reports, preserving typed generation-specific witness paths, incomplete
  coverage and unknown counts while escaping labels for each output format.
- Add retained impact report task and local canonical JSON persistence, plus a read-only
  conditional MCP tool using the same bounded report and renderers. Incomplete
  analyses remain explicit; reports are not automatically shared.
- `woods:validate` and `woods_status` report whether the index can take an incremental run (`Incremental: ready` or `needs full extraction (<reason>)`, `index.incremental` in the status payload), separately from whether it is readable. Reasons cover a legacy flat layout, a 1.x writer, an unreadable manifest and a missing or malformed source reference cache, which is read through the writer's own cache reader. Older indexes still pass validation, the incremental writer still refuses before publishing, and its refusal messages now point at `woods:validate`.
- Index MCP read tools (`lookup`, `search`, `dependencies`, `dependents`, `structure`, `graph_analysis`, `domain_clusters`, `pagerank`, `framework`, `recent_changes`, `trace_flow`, `diagram`, `woods_status`) accept an optional `root`, the path of a linked worktree of the served repository. One server then answers each call from that worktree's index, pinned to one generation. A path outside `git worktree list` is refused with `invalid_params` naming `root`. Calls without `root` are served as before, and `woods_status` gains a `worktrees` section listing each routable worktree with its generation, branch, SHA and watcher.
- Every class-based unit records an `:inheritance` dependency edge to its
  application-defined parent class, typed as the unit the parent's own
  extractor publishes: models (STI parents), Phlex and ViewComponent
  components, jobs, serializers, services, plain Ruby objects, policies,
  decorators, validators, managers, libraries, Action Cable channels and
  GraphQL types join controllers and mailers, which already carried it
  (LOS-124). The parent is the runtime superclass, never a parsed name. A
  framework or gem parent, an abstract Active Record base (which the model
  extractor never publishes) and any parent no extractor publishes record no
  edge, so the graph carries no edge to a missing unit.
- Index modules declared in an initializer. A module with behavior whose canonical declaration is a file under `config/initializers/` now becomes a `concern` unit at that path, whichever class includes, extends or prepends it, so edges to it land. A reopening of a module declared elsewhere, and a namespace wrapper with no methods of its own, produce no unit.
- Publish optional `flows/by_unit.json` with typed unit-to-entry-point membership
  for precomputed flows, maintained across incremental replacement and deletion.
  Older flow generations reconstruct the inverse from retained flow documents
  on the next flow delta.
- Extract `.jbuilder` templates under `app/views` as `view_template` units with
  `template_engine: jbuilder`. Partials come from `json.partial!` and from the
  `partial:` option of any `json.*` call. A partial whose path is built at
  runtime (a helper call or an object) is listed in the new
  `unresolved_partials` metadata instead of becoming an edge.
- Job units now publish their resilience facts (W-4, #754): `retry_on`, `discard_on`, `rescue_from`, `around_perform` and `rescue_handlers` (every handler in registration order, with `declared_in` and the literal `wait`, `attempts`, `queue`, `priority`, `jitter` and `block` options), plus `resilience_source`. With the job class loaded they come from the class itself (`rescue_handlers`, `_perform_callbacks` under the application root), so a declaration inherited from `ApplicationJob` or added by a concern counts and framework callbacks are left out; options are read from the handler's closure without calling it. Without the class they come from the class body's calls. Every key is present, so an empty `retry_on` states that the job does not retry.
- Add the `js_module` unit type: one shallow unit per JavaScript or TypeScript
  file under `config.javascript_paths` (default `app/javascript/**/*.{js,ts,jsx,tsx,mjs}`
  and `app/assets/javascripts/**/*.js`; vendored, generated, minified and
  declaration files excluded, and JavaScript tests, mocks and spec helpers
  skipped unless a configured glob names them). A linear token pass, with no JavaScript
  toolchain, records exports, imports resolved to local module paths,
  `via: :import` edges, the module kind (`stimulus_controller`, `alpine_data`,
  `stencil_component`, `custom_element`, `module`) and the names it is
  registered under (`application.register`, the `*_controller` filename
  convention and loader directories, `Alpine.data`, `Alpine.store`,
  `window.name = function`, Stencil `@Component({ tag })`,
  `customElements.define`). Source over 200 KB is omitted and flagged
  `source_omitted`.
- The Index Server's `lookup` answers one method of a unit. `PostsController#create` or `Post.recent`, when it is
  not itself a published unit and its owner is, returns that method's file and line range, its published source
  lines and source text, stated as a member of the owner unit (`_meta.member_of`), not a unit of its own. Lines come
  from the published method table, or a Prism walk of older units' source; a method inlined from a concern names the
  concern's file, and counts only when the including class responds to it: its instance methods (a `module_function`
  as the private instance method the class receives) and its `class_methods do` definitions, never the concern's
  own `def self.x`, `class << self` or the singleton copy of a `module_function`.
  An owner without the method still answers `not_found`, now saying the owner exists and the method is not in its
  published source. An identifier that is a published unit keeps resolving to it.
- `woods:markdown` exports extraction data as a folder of plain Markdown notes with relative Markdown links, replacing the Obsidian-only export as the supported export path. `WOODS_MARKDOWN_OBSIDIAN=1` selects the Obsidian flavor (wikilinks, tags, aliases, callouts, `.obsidian/` config and `Units.base`). Settings read `WOODS_MARKDOWN_DIR`, `WOODS_MARKDOWN_INCLUDE_SOURCE`, `WOODS_MARKDOWN_INCLUDE_FRAMEWORK` and `WOODS_MARKDOWN_FORCE_PURGE`, falling back to the matching `WOODS_OBSIDIAN_*` variable. `Woods::Obsidian::VaultExporter` takes a new `obsidian:` keyword that defaults to `true`, so direct callers keep their output.
- Controllers built on `ActionController::Metal` (a health check or webhook endpoint that skips `ActionController::Base`) are now indexed as controller units with `metadata.metal: true`, so the routes that dispatch to them resolve instead of being reported as `missing_controller`. Their actions follow the same admission rule as other controllers, and a Metal controller with no callbacks module has an empty filter chain. Every other controller unit now carries `metadata.metal: false`.
- Each `method_effects` entry gains `analysis_status` (`analyzed` or `source_unavailable`), as callbacks have, so an empty entry can be told from a method whose text could not be read. A `source_unavailable` method is now listed. Existing keys are unchanged.
- Attribute side effects to public methods. Model, service, job, PORO,
  manager, mailer and controller units gain `metadata.method_effects`: per
  public method, the jobs enqueued, mail sent, services called, columns
  written, events published and HTTP clients called, with the effects of
  same-class methods it calls under `via_method` (three calls deep). Their
  existing `job_enqueue`, mailer and service edges gain `through`, naming the
  public methods that reach the target; no edge is added or removed, and
  `dependents` answers are unchanged. `config.method_effects_limit` (default
  50) caps the map per unit and sets `method_effects_truncated`. Callback
  metadata is unchanged. Run a full extraction to populate existing indexes.
- Verified constant reference spans for a module passed to a receiverless `include`, `extend` or `prepend` (also inside `included do` blocks) gain `mixin` naming that call, so a reader can tell a module inclusion from a call. `kind` stays `constant`. The reference cache moves to format 8: run one full extraction before the next incremental one.
- Model units now record `metadata.attribute_writers` (woods#797): every attribute an instance accepts through a public writer, read at runtime. The list includes writers from the class body, concerns and other modules (association and collection-id writers, nested attributes, `has_secure_password`, store accessors, `attr_accessor`), plus attribute names and aliases whose writers Rails generates lazily. Writers that `ActiveRecord::Base` itself defines are left out. Woods Map uses it to check permitted params against the model. Additive: `instance_methods` is unchanged.
- `trace_flow` and `woods:flow` accept model event entry points (W-5, #755): `Post@create`, `Post@update`, `Post@destroy`, `Post@after_commit(create)` and `Post@after_commit`. The flow lists the model's callbacks for the event in the order Rails runs them, keeping only those whose `on:` scope admits it, and expands each callback the model defines, so an `after_commit` that enqueues a job continues into the job. A callback the unit does not define is listed with `unexpanded` and its reason. Assembled on demand; `precompute_flows` still covers controller actions only.
- Model units carry `metadata.origin` (#995): `app`, `framework`, `gem` or `unknown`, from the file that first defined the model's constant, by the same rules as callback `origin`. A gem model the application reopens stays `gem` while its `file_path` names the application file. A pending autoload, a class Ruby has no source site for, or a name that now resolves to another class is `unknown`, and nothing is loaded to decide. No model is hidden. The extractor reference no longer says models must be table-backed: every named, non-abstract `ActiveRecord::Base` descendant except `HABTM_` join classes is extracted, with or without a table.
- Index classes nested in GraphQL type files. A nested class with a method of its own, a `Struct.new` / `Data.define` subclass, or an exception class (`Error` / `Exception` superclass) declared inside a GraphQL type, mutation or resolver file now becomes a `poro` unit at that path through the owner fallback, so references such as `Types::CartType::DiscountWithCart.new` land on a unit. The same rule now admits exception and value classes nested in a namespace file; a bare class stays a namespace. Run a full extraction after upgrading; incremental extraction then redoes a file's nested units whenever its GraphQL unit is written.
- Fall back to the PORO path for owned files whose extractor emits nothing (#672). Ruby under `config.unclaimed_ruby_paths` that a file rule owns, but for which every owning extractor produced no unit (helpers beside a serializer base, `module_function` or nested modules in a services directory, GraphQL batch loaders, custom fields, and a superclass-less `Resolvers::Base`), now becomes `poro` units marked `discovered_via: "owner_fallback"`. Full and incremental extraction make the same per-file decision. The GraphQL exclusion now uses the graphql extractor's own admission rule. Incremental extraction also drops a PORO unit whose class joins a class-discovered family through another file, and restores one when a reload drops it, so the result matches a full run. `skipped_files.json` keeps `rejected_by:<extractor>` only for files with no unit after the fallback.
- ERB view templates now record partial locals (woods#798):
  - `metadata.partial_renders` on every template: each literal partial render with the partial name, the render edge's `target`, the `locals` keys it passes, the `implicit_local` that an `object:`/`collection:` render defines (from `as:` or the partial's name), `dynamic_locals` when a key cannot be named, and the `line`.
  - On partials, `metadata.locals_read`: the bare identifiers and literal `local_assigns` keys the template reads. The list is lexical and wide, because a helper call reads the same as a local.
  - `metadata.locals_read_dynamic`: set when locals are reached by a computed key or through `binding`.
  - `metadata.locals_declared`: the strict locals a `<%# locals: (...) %>` magic comment declares.

  All four are read from the template's syntax tree, so markup and comments never contribute. Haml and Jbuilder templates publish none of these keys yet; an absent key means not read, not none.
- The Index MCP server has an always-on `path` tool that answers "how does unit A reach unit B" with the shortest
  chain of published edges from `from` to `to`.
  Each hop names both units, their types and every `via` label on that edge.
  - **Arguments:** `from` and `to`, `from_type` and `to_type` for an identifier registered under several unit
    types, `max_depth` (1 to 20, default 10), `max_nodes` (1 to 10000, default 10000), `direction` (`forward`,
    or `either` to also try `to` reaching `from`) and the worktree `root`.
  - **Search:** breadth-first over the pinned generation's forward edges, with neighbours visited in sorted
    order, so the same shortest path is returned whatever order the units were extracted in.
    A path never passes through a documentation unit. Nothing is computed at extraction.
  - **No path** is a successful answer.
    It says whether the search was exhaustive or stopped by `max_depth` or `max_nodes`, so a bounded search is
    never read as "not connected".
  - **Refusals:** an unknown end is `not_found` with near matches, and an identifier registered under several
    types with none named is `ambiguous_identity` with the candidate types.
  - `Woods::DependencyGraph#shortest_path` (`Woods::ShortestPath`) is the search.
  - The Index Server defines 32 schemas; 16 register in the packaged default.
- Sidekiq periodic registrations made through a numbered (`_1.register`) or `it` block parameter are now
  extracted. A registration whose cron is computed rather than a string literal keeps its unit with
  `cron_expression: nil` and the argument's source in `metadata[:cron_source]`, and logs a warning.
- `graph_analysis.json` now publishes `domain_clusters` and `stats.domain_cluster_count` (#799). Until now only the `domain_clusters` MCP tool returned them. These are the namespace-seeded clusters `GraphAnalyzer#domain_clusters` computes, over the application's own units: the types that carry a container, with source inside the application. Framework sources, engines, tests, configuration and gem-defined models such as `ActiveStorage::Blob` take no part. Each cluster also lists `typed_members`: each member's identifier with the type of its graph node. Full and incremental runs publish the same clusters for the same graph.
- Add `Woods::PublishedIndex#flow_entry_points(identifier, type:)` and `#flow_document(entry_point)`,
  which read `flows/by_unit.json` and indexed flow documents from the reader's pinned generation through
  the bounded no-follow artifact reader. Absent flow artifacts return `nil`; malformed, mismatched or
  symlinked ones raise `Woods::PublishedIndex::CorruptArtifactError`.
- Index more of the Rake DSL. `Rake::Task["a"].enhance(["b"])` adds a `task_dependency` edge from `a` to `b` and lists the enhancing file in `metadata.enhanced_in`; an enhanced task that no configured file defines still gets a unit, with `metadata.kind: "enhancement"`. `execute` joins `invoke` as a `task_invoke` edge. Task classes such as `RSpec::Core::RakeTask.new(:docs)` become units with `metadata.task_class`, and a definition inside `if`/`unless` records the condition in `metadata.conditions`. `multitask`, `file`, `directory` and `rule` definitions are indexed, and every rake unit carries `metadata.kind`.
- Record the literal commands a rake task runs in `metadata.shell_commands`: arguments to `sh`, `system`, `exec`, `spawn` and `Open3`, backtick and `%x` strings, and string arguments to helper methods defined in the rake files or their support files that shell out themselves. Credentials are redacted before publication: everything `ConfigSourceGuard` withholds (known credential shapes, URL userinfo), the value of a credential-named `NAME=value` assignment or `--flag`, the value after `Bearer` or `Basic` or of a credential-named header, the password of `-u user:password`, the password flag of tools that take one (`mysql -p`, `sshpass -p`, `docker login -p`, `redis-cli -a`), credential-named query parameters, credential literals inside a quoted argument such as a JSON body, the credential after any `Authorization:` scheme, and what `echo` or `printf` pipes into `--password-stdin`. A quoted value with spaces is redacted whole, and a quoted argument (a `bash -c` body) is read as a command line of its own. Each command is then cut to 200 characters. No edges are added.
- Index Ruby files under a rake directory (helper modules, core extensions) as `rake_task` units with `metadata.kind: "rake_support"`, identified by their root-relative path, with the modules, classes and methods they define in `metadata.constants` and `metadata.methods`. A task gains a `method_call` or `code_reference` edge to each support file it calls into or names. Files another extractor owns (a rake directory inside `lib/`) are left to that extractor.
- Add `config.rake_task_paths` (default `lib/tasks/**/*.rake`, `rake/**/*.rake` and `Rakefile`) to choose the files `RakeTaskExtractor` reads. Tasks in a root `rake/` directory and in the `Rakefile` are now indexed. Each entry is a relative file path, `dir/**/*.ext` or `dir/*.ext`; the setter raises `Woods::ConfigurationError` for anything else and keeps the previous value. The same entries drive incremental dispatch and the watch daemon, which re-extracts a change under any configured directory. Changing the value needs a full extraction.
- Link code to the configuration files it reads with `reads_config` edges (#678). `config_for(:name)`, `YAML.load_file` / `safe_load_file` with a literal or `Rails.root.join` literal path, and reads through a constant listed in `config.settings_readers` (for example `[{ constant: "Settings", file: "config/settings.yml" }]`) each add an edge from the reading unit to the `config_file` unit, so `dependents` on a configuration file lists its readers. The target comes from the reader's own source and configuration, and a path that is not an indexable configuration file yields no edge.
- Publish static and ambiguous constant reference spans, and declaration spans
  for associations, callbacks and scopes, in `metadata.references` (#751).
  - An unresolved occurrence whose literal spelling names indexed units gets
    `confidence: "static"` with its one target, or `confidence: "ambiguous"`
    with every typed candidate.
  - Association, callback-method and scope macros get spans where runtime
    metadata confirms them.
  - None of these adds a dependency edge.
- Publish `metadata.methods` on class-based units (#752): name, kind, line
  range, visibility and owner in published-source coordinates, including methods
  of concerns inlined as display blocks.
- The internal reference cache advances to format 7. Run one full extraction
  before resuming incremental extraction or targeted refresh.
- Regression specs: `after_update_commit` and `before_validation ..., on: :update` publish `on: ["update"]` from the real Rails lambdas, and a service object called from a PORO, a job and another service reports each caller as a dependent, before and after one caller stops calling it.
- Report persistent generation retention pins to readers: `Woods::PublishedIndex.retention_pins(index_dir)`
  returns the pinned generation numbers, and `woods_status` adds `index.retention_pins`. Unreadable pin
  state raises from the Ruby API and reports `retention_pins: null` with `retention_pins_error` in status,
  never an empty list.
- Units that reach a controller through a route helper now publish `metadata.route_helper_references` (woods#795): each `_path`/`_url` helper resolved through the live named-route map, with its route name, controller, action, verb, path and `via` (`link_to`, `redirect_to` or `form_action`). Navigation edges are unchanged and still name only the controller; before this, every helper after the first one per controller was dropped. Controllers, mailers, Phlex and ViewComponent components and view templates publish it when `extract_navigation_edges` is on. Run a full extraction to populate retained indexes.
- Give route units a file and a line, and index route draw files (#678). Where the runtime exposes `route.source_location` (Rails 7.1+ with `ActionDispatch::Routing::Mapper.route_source_locations` on, the development default), a route drawn in `config/routes.rb` or under `config/routes/` carries that file as its `file_path`, a `line_number`, and a `drawn_in` edge to the file. Every route file is also a `route_file` unit holding its source, the routing DSL calls it declares, the files it draws (`draw` edges) and the routes located in it, so draw files are indexed on runtimes that expose no locations too. A location outside the route files, in a gem, or pointing at a missing file is ignored.
- `lookup` flags a controller's routes that no action answers.
  `metadata.routes` lists every route drawn to the controller while `metadata.actions` lists only the actions it has,
  and nothing marked the difference: `resources :things` on a controller with three actions read as seven live routes.
  A controller unit now carries `metadata.routes_without_action`, the sorted action names, after `routes`,
  and the text formats mark each one in `routes` as `destroy (no action)`.
  It is the `missing_action` verdict of `graph_analysis`' `unresolvable_routes` for the same generation,
  so an inherited or gem-defined action, an implicit template and `action_missing` are never flagged.
  The key is absent when every route has an action, and is added at read time, not stored in the unit JSON.
- The `schema` diagram draws a `database_table` unit's foreign keys: its own and, when the generation carries reverse edges, the keys of other tables that point at it, with the table holding the key on the many side. Depth and the table budget work as for a model; a model's diagram is unchanged.
- `woods:seed[<other checkout's index>]` gives a new worktree an index by copying another checkout's published generation and running an incremental update for what differs, instead of a full extraction. The copy is built beside the output directory and published by renaming `generation.json` last. Manifest provenance and the recorded source root describe the new worktree. A seed from another Woods version, a dirty or moved checkout, an unknown commit, a changed boot input or a different configuration falls back to a full extraction and says why.
- Add Woods-checkout `woods:self_docs` and `woods:self_impact` tasks for atomic, browsable static guides and generation-bound impact reports without MCP or Rails boot. Preserve explicit owner-inference, parse, input and budget limits; support selected retained baselines for deletions. Map reference-only Ruby helpers under `spec/` and ignore comment/string-only constant mentions.
- Preserve canonical and occurrence seeds for reopened definitions, and treat include/extend-only modules as definitions in both self-impact reports and the existing affected-spec selector.
- The Index Server names the index it serves. `initialize` instructions lead with the checkout (directory name and path), branch, generation number and `updated_at`, and the Woods build that wrote the index, followed by `WARNING:` lines for a checkout, branch or build mismatch. `woods_status` leads with an `identity` block carrying the same plus `client_matches` (the index's checkout versus the launcher's), `client_root`, `client_branch`, `branch_matches` and `build` (writer versus reader). Identity costs two small file reads before the handshake. See [served index identity](docs/MCP_SERVERS.md#served-index-identity).
- Manifests record the writer's git revision: `woods_revision` (the Bundler git source's locked revision, or `HEAD` of a checkout rooted at the gem root; `null` for a released gem), `woods_revision_dirty`, and the indexed application `root`. A reader at another version string says "Index written by Woods X, this reader is Y; run `woods:extract` or request a re-index."; one at the same version string but another revision says "Index written by a different Woods build (<rev>)". A read that fails a payload guard under such a gap answers with that message (`index_build_mismatch`) instead of `typed unit identity mismatch` / `corrupt_artifact`, and `woods_status.index.incremental` reports `cause: "build_mismatch"` with a `build mismatch (...)` status instead of "needs full extraction".
- Extract Sidekiq-Cron jobs registered in Ruby config sources (`config/initializers/**/*.rb`,
  `config/environments/*.rb`, `config/application.rb`) as `scheduled_job` units with format
  `:sidekiq_cron_ruby` and a `:scheduled` edge to the job: `Sidekiq::Cron::Job.create(...)`,
  `Sidekiq::Cron::Job.new(...).save`, and `load_from_hash` / `load_from_array` (and their bang forms) with
  a literal Hash or Array. A Ruby config source is parsed once for all of its schedule registrations.
- Extract Sidekiq Enterprise periodic registrations (`mgr.register(cron, job_class, options)` inside a
  `periodic` block) from `config/initializers/**/*.rb`, `config/environments/*.rb`, and
  `config/application.rb` as `scheduled_job` units with a `:job` edge to the registered class (#668).
  Options are kept in metadata and a class that is not loaded is reported as a warning. Those sources
  are now recorded as scheduled-job inputs; editing one still requires a full extraction, as before.
- Extract Sidekiq schedules from `config/schedule.yml` (format `:sidekiq_schedule`; Sidekiq-Cron's default
  schedule file and a common separate sidekiq-scheduler file) and from the `:scheduler: :schedule:` section
  of `config/sidekiq.yml` (format `:sidekiq_scheduler`) as `scheduled_job` units with a `:scheduled` edge.
  Both record the sidekiq-scheduler schedule type (`cron`, `every`, `interval`, `at`, `in`). Editing
  `config/schedule.yml` re-extracts scheduled jobs incrementally; `config/sidekiq.yml` stays a restart
  trigger, so its edits still need a full extraction.
- Extract sidekiq-scheduler schedules set in Ruby config sources (`Sidekiq.schedule = { ... }` and
  `Sidekiq.set_schedule(name, { ... })` with literal hashes) as `scheduled_job` units with format
  `:sidekiq_scheduler_ruby` and a `:scheduled` edge to the job. Each unit records its `schedule_type`
  (`cron`, `every`, `interval`, `at`, or `in`) and that value; `every`/`interval` durations are
  humanized. A name without a `class` key is used as the class, as sidekiq-scheduler does.
- Report swept Ruby files that produced no unit (#672, #663, #664, #673). `Woods::SkippedFiles` lists every `.rb` file under `config.unclaimed_ruby_paths` and `app/models` that no unit names, each with a reason: `rejected_by:<extractor>` (a file rule or class-discovered extractor owns it and emitted nothing), `parse_error`, `no_declaration`, `namespace_only`, or `not_owned` (unloaded, reopened from another file, or methods defined elsewhere). A file's own shape decides first: a namespace-only module under an owned directory reads `namespace_only`, not `rejected_by` its owner. The report is a pure function of the tree and the unit paths, so full and incremental runs agree. `woods:extract` prints a one-line summary and `woods:validate` prints it as information, never as a failure, from the published `skipped_files.json`, which every full and incremental run writes into the generation payload. An incremental run whose only change is a skip reason still publishes the updated report; a run that changes nothing stays a no-op.
- `skipped_files.json` lists template files a sweep glob names. Add a glob such as `config/**/*.erb` to `config.unclaimed_ruby_paths` and each ERB, HAML, Jbuilder, or Slim file it matches that no unit covers is reported with a reason: `non_view_template` (a template outside the view directories, such as a crontab template), `unsupported_template_engine` (a view no registered engine reads), or `rejected_by:view_templates`. A template beside the Ruby file of a unit (a component sidecar) counts as covered. Templates are never swept as Ruby, and the default globs name none, so the report is unchanged until a glob is added.
- Report changed source, metadata, and dependency facets on modified units in
  SQLite and JSON snapshot diffs and `snapshot_diff` MCP details (#760).
- Source freshness results carry `coverage: { recorded_files, verified_files }`: how many of the generation's recorded paths the check read with an unchanged identity. A quick check that stops at its time limit with no drift can now be reported as "no drift in N of M" rather than a bare `unknown`.
- Publish verified `code_reference` edges from every constant-owned unit type (#655). Phlex components, view components, GraphQL types, mutations, resolvers and queries, mailers, serializers, decorators, validators, policies, managers and channels are now callers in the source-reference pass, beside models, controllers, services, POROs, library units, concerns and jobs. `dependents` of a model or service now lists the components and GraphQL units that read it, and a GraphQL unit follows a constant created after it without its own file changing.
  Each caller type has an explicit list of target types. By default a component adds no `code_reference` edge to another component, and a GraphQL unit adds none to another GraphQL unit: `render`, `slot`, `type_reference` and `field_resolver` edges already state those relationships. Every other pair is on.
  Expect the edge count to rise. On the test application scaled to 1,200 components with 9 non-component references each, the pass added 10,799 component edges (2,414 to 13,213 edges in total) and its full-extraction time went from 0.6s to 1.0s.
- Application units now record the size of their own source file as `metadata.source_size` (#810): `lines`, every line, and `loc`, the lines with anything but whitespace. Their graph nodes record both as `lines` and `loc`. The count is of the file, not of the unit, so a model's inlined concerns are not added and two units read from one file carry the same numbers. Routes, generated classes (their file is the declaring unit's), framework and gem sources, engines, configuration, migrations and tests carry no size. With Packwerk packages, `graph_analysis.json` gains `package_sizes`: each package's distinct files, `lines`, `loc`, and `loc` by unit type. Full and incremental runs publish the same values. See [Source size](docs/EXTRACTOR_REFERENCE.md#source-size).
- State machine units publish `transition_callbacks` (#796): each `before_transition`, `after_transition`, `around_transition` and `after_failure` call as `{ kind, on, from, to, method, block, side_effects }`. The scope is the literal one and is never evaluated; a non-literal field stays empty and is named in `unresolved`. A symbol method defined in the model file or an included `app/models` concern gets the same side-effect analysis as model callbacks (columns written, jobs enqueued, services, mailers, operations); a block, a proc or a method defined elsewhere is marked `unanalysed`. A schema change now re-runs the state machine family during incremental extraction, since columns written depend on the model's columns.
- `woods:stats` prints `code_reference` edge counts grouped by caller unit type under the dependency graph section, so a host can see what the caller expansion added (#655).
- `incremental_blast_radius_depth = :structural` bounds an incremental run's blast radius by edge kind instead of by hop count (#946, opt-in while it is measured). Inheritance, include and extend edges carry a change to any depth, so an STI grandchild still follows an edit to its grandparent; every other edge carries it one hop, and the walk stops there. The default stays the unbounded closure. A nested `has_many :through` is not covered; see `docs/INCREMENTAL_EXTRACTION.md`.
- `database_table` columns carry `default_digest` (16 hex characters of SHA-256 over the default and its function, `null` without one), so a changed default is a modified column in the impact report's `column_changes` while default values themselves are still not recorded (#824).
- Test units gain `metadata.examples`: each RSpec and Minitest group and example with its label, 1-based line extent and `focus`, `skip` or `pending` marker, read by static parsing. A label is named only where the source states it; dynamic labels are `null` and marked `dynamic`. Nothing runs.
- Link test files to the test support they use: `it_behaves_like`, `include_examples` and `it_should_behave_like` (`behaves_like`), `include_context` (`includes_context`), `include HelperModule` (`includes_helper`) and custom matcher calls (`uses_matcher`) become edges to the defining `test_support` unit.
  Test mapping metadata gains `shared_contexts_used`, `helpers_included` and `matchers_used`.
- Index test support files as `test_support` units: helper modules, shared examples and contexts, custom matchers, suite configuration, support classes and scripts under `config.test_support_paths`, plus factory-directory files that declare no factory.
  Each unit records its kind, the names it defines, and the test types its helper modules are included for.
- A model with a `has_many :through` or `has_one :through` association now publishes a `through_chain` dependency edge to every model the association's reflection chain passes through that it does not already reference. Its published association metadata (the foreign key, the target) is read from those reflections, so `Owner has_many :parts, through: :bridges`, where Bridge's own `:parts` runs through Link, depends on Link. The edge puts Owner one hop from Link, so a `:structural` incremental run re-extracts it when Link changes; before, Owner kept the old foreign key (#961). A chain Rails cannot reflect on adds no edge.
- Add tokenized multi-word, segment-aware (camelCase, `::`, `_`), and relative-path matching to index and MCP `search`,
  with deterministic exact > prefix > all-token identifier > path ranking, graph in-degree centrality tie-breaking,
  exact `total_matches` for typed in-memory identifier searches (`null` on legacy untyped summaries), and
  `offset`/`limit` pagination.
- Sweep Ruby under `app/` that no extractor claims (#672). Helpers, view models, routing constraints, an app-local `app/lib`, and non-component Ruby beside components now become `poro` units with `metadata.discovered_via: "unclaimed_sweep"`, including mixin modules with only instance methods. A path is swept when it matches `config.unclaimed_ruby_paths` (default `["app/**/*.rb"]`), is not under `app/assets` or `app/javascript`, and no `PathDispatcher` file rule owns it; full and incremental extraction share that per-file decision. Classes owned by a class-discovered extractor (controllers, mailers, channels, components, jobs, serializers, GraphQL) are never emitted by the sweep, and a swept class must be canonically declared in its file. Changing `unclaimed_ruby_paths` needs a full extraction.
- `graph_analysis.json` gains an `unresolvable_routes` section (with `stats.unresolvable_route_count`) listing routes whose controller has no indexed unit (`missing_controller`) or whose action is not among the controller's actions (`missing_action`). The report is computed from the dependency graph, which now records `actions` on controller nodes and `route_action` on route nodes, so it follows controller edits in incremental runs without re-extracting routes. Controllers a gem or engine defines are not reported, and routes with no controller or action (mounts, redirects, Rack endpoints) are skipped. `woods:validate` prints one warning per entry; its exit status is unchanged.
- `woods:validate` warns once per table a declared external consumer names
  that the live schema did not have at extraction time, read from each
  `external_consumer` unit's `tables_missing`. Advisory: the index stays valid.
- Publish verified constant-read occurrences in `metadata.references` using annotated-source lines and UTF-8 byte columns/lengths (bounded progress on #751). Preserve duplicates and whole qualified constants independently of dependency edges; omit spans when original source placement cannot be proven. Incremental updates reconsider unchanged callers and preserve timestamps, Git facts, chunks and prior generation bytes during reference-only rewrites.
  The source-reference cache moves from format 4 to 5. Run one full extraction before resuming incremental maintenance after upgrading; an incompatible baseline leaves the active generation intact. Qualification passed 273 focused examples and two booted equivalence examples. A corrected same-path comparison on the frozen synthetic rails-8.0-large corpus validated 111 spans across 40 units and identical source for all 449 typed units; actual complete unit JSON grew 1.182258%, including empty arrays. The earlier different-path comparison failed source equality and was not a pass. See [index-layout qualification](../docs/INDEX_LAYOUT.md#constant-reference-spans) for exact revisions and separate private-cache/total bytes. Other reference kinds and method-target evidence (#756) remain separate; this does not complete #751 or establish method-level reverse impact.
- Added the `woods-map` skill (`plugin/skills/woods-map/SKILL.md`, plugin `2.4.0`)
  and integrated Woods Map setup, diagnostics, and deep-link workflows across
  `woods-setup`, `woods-agent-enable`, `woods-investigate`, `woods-diagnose`,
  and `docs/AGENT_GUIDE.md`.
- `woods_status` reports `index.history.state` (`current`, `stale` or `unknown`) by comparing the HEAD recorded in the published generation with the live HEAD. A commit with no source change now shows history as stale even when source freshness is current. The live HEAD resolves through `Woods::GitProvenance`, so linked worktrees and `WOODS_GIT_DIR` behave as they do during extraction; the repository is the application root recorded in the generation, never the one enclosing the index directory. A missing or unreachable root, or a directory Git cannot resolve, is `unknown`, never stale. `head_git_sha` and `git_sha_matches_head` use the same root.

### Build

- The CPU guard on uncertain-affix matching compares growth, not an absolute time.
  It failed once under coverage at 0.10006 s against a 0.1 s limit.
- The incremental-equivalence oracle compares `dependency_graph.json` byte for byte instead of as sorted, rounded
  sections: both paths already serialize it key-sorted, and every comparison measured was byte-identical.
- The incremental-equivalence oracle declares every field it does not compare once, in `IndexComparison::MASKS`,
  each with the reason a full and an incremental run may differ there; examples that compare a document themselves
  name a mask from the table instead of dropping keys. A red comparison ends with the masks in effect and prints
  their reasons (`WOODS_DIFF_MASKS=1` prints them on success too). A self-check changes one value at a time in a
  real index and requires a difference outside every mask and none inside one, and a budget fails any mask that
  hides a whole section or artifact, or over a tenth of a document, without declaring itself wide.
  Opt-in masks are probed too, each under the default set plus itself, and a declared mask no probe reaches fails.
- The incremental-equivalence oracle compares `source_inputs.json` except its keys, stamps, capture accounting and the
  documented runtime case. Scope paths an incremental run records differently from a full run are declared per example
  as known differences, so they stay listed rather than hidden.
- The incremental-equivalence oracle compares `source_references.json`, except each file's keyed identity digest.
- Lines are limited to 120 columns in every file type.
  RuboCop's `Layout/LineLength` now covers `lib/woods/mcp`, `lib/woods/extractors` and `lib/tasks`, which it excluded.
  `script/check-line-length` holds the Markdown, YAML and shell lines a pull request adds to the same width
  and runs in the CI lint job; existing lines are not reflowed.
  Markdown prose is written one sentence per line.
- The CI `build` job now runs on `ubuntu-24.04`, not `ubuntu-latest`.
  It pins Ruby 3.3.10 exactly so the release artifact rebuilds to identical bytes.
  That patch is not built for Ubuntu 26.04, so the job failed once `ubuntu-latest` moved to it.
- On a pull request, the CI rows that do not run (unit specs on Ruby 3.0, 3.1 and 3.2; booted extraction on
  Rails 6.0, 6.1, 7.0 and 7.1) keep their names and still finish green in seconds without running a test.
  A new check, `Not run on this PR: Ruby 3.0-3.2 units, Rails 6.0-7.1 booted (label full-matrix to run)`,
  lists them in its name, step summary and a notice; it exists only on pull requests that skip them.
  The `full-matrix` label runs every row on a pull request: adding it dispatches CI on the branch
  (`.github/workflows/full-matrix.yml`), and later pushes to the labeled pull request run every row.
  A `CI gate` check needs every other CI job and fails when any fails or is cancelled, giving rulesets one
  stable context to require.
- The test bundle and the hosted Puma 8 rows exclude Puma 8.1.0 (`!= 8.1.0`).
  With the Woods plugin and workers above 0, a Puma 8.1.0 cluster stop through the control app or Ctrl-C never returns.
  Puma fixed it upstream in 8.1.1 (puma/puma#4135).
  `WOODS_PUMA_REQ` accepts a comma-separated requirement.
  `docs/WATCH_DAEMON.md` and `docs/TROUBLESHOOTING.md` list 8.1.0 as a known limit.

### Changed

- Incremental extraction re-runs the Phlex and ViewComponent families whenever a Ruby file changes, re-runs view components when a sidecar template changes, and re-runs controllers when a Ruby file under a component directory changes. Their `render` and `slot` edges are resolved against the loaded constant tables, so a newly created component retargets the units that already render it, and no graph edge could reach them otherwise. Units whose output did not change are not rewritten.
- During extraction the inlined concern blocks of a unit's source are now decoded once, not four times.
  The method table, the callback declaration sites and the file-line locator of each split the source into lines and
  scanned it for block frames on their own; they now share one result per distinct source for the run.
- The Console MCP server is removed.
  It let an agent query a live application through Active Record and filtered secrets out of the output.
  That filtering cannot be made complete, and keeping it safe is not viable, so Woods no longer ships it.
  Gone: the server and its tools, the server behind `rake woods:console`, `exe/woods-console` and `woods-console-mcp`,
  the automatic `/mcp/console` mount, the Console section of the install template, and the Console guide.
  Those entry points remain only to stop with the removal message (see the upgrade notes).
  The credential scanner that extraction and the exports use stays, as `Woods::CredentialScanner`.
  `docs/CONSOLE_REMOVED.md` lists the cleanup steps.
- `scheduled_job` units describe many more cron shapes in `metadata[:frequency_human_readable]`, for every
  schedule format (Sidekiq-Cron YAML, Whenever quoted cron lines, Sidekiq periodic registrations, and the
  new Sidekiq-Cron and sidekiq-scheduler sources): every N minutes, hourly at :MM, every N hours at :MM,
  daily at HH:MM, weekly on <day> at HH:MM, weekdays and weekends, monthly on day D at HH:MM, yearly on
  <month> D, a minute step or list within one hour range (`*/15 9-17 * * 1-5` is
  `every 15 minutes from 09:00 to 17:45 on weekdays`), a month restriction (`0 9 * 6 *` is
  `daily at 09:00 in June`), day and time lists and ranges, `@daily`-style nicknames, a leading seconds
  field, and a trailing time zone, e.g. `0 7 * * *` is now `daily at 07:00` instead of the raw cron line. Every
  description that names a day includes its time and uses plain day numbers, so the former fixed wording
  changes too: `0 0 * * 0` is `weekly on Sunday at 00:00`, `0 0 1 * *` is `monthly on day 1 at 00:00`,
  and `0 0 1 1 *` is `yearly on January 1 at 00:00`; `every minute`, `every hour`, and
  `daily at midnight` are unchanged. Any shape the describer does not cover is still echoed raw.
  Consumers that matched the raw cron text in this field should read `metadata[:cron_expression]`.
- **Edge contract change:** each entry in a unit's `dependents` now carries `via`, the edge kind: `{ identifier, type, via }`. A caller that reaches a unit through two edge kinds (say `type_reference` and `code_reference`) still appears twice, but the rows are now distinguishable. The change is additive: readers that use only `identifier` and `type` are unaffected. See the published index layout.
- `dependents` lists code first, then tests, schema, documentation and the rest, at each depth and under each row (`dependencies` keeps its order: forward rows carry no family). In identifier order a model's first rows were its agent-instruction and documentation files, and a first page of 50 could hold no code. Rows, counts and `families` are unchanged; only their order and therefore the contents of each page.
- `dependents` and `dependencies` on an identifier the index lacks are now flagged as an error (`isError`, `_meta.error_code: not_found`, `_meta.suggestions`), as `lookup` already was. The structured payload still answers `found: false`.
- `lookup`'s Markdown, plain and Claude renderers leave out metadata values that say nothing: nil, empty strings, empty lists, and hashes holding only those (an association's `through: , through_db: , polymorphic: ,`; a callback's six empty side-effect lists). `false` and `0` are kept. The JSON renderer and the structured payload are unchanged.
- An incremental run writes the manifest's `counts` in the order a full extraction does, so `woods:stats` lists unit types the same way for both.
- `config.extractors` is deprecated. It never selected extractors, and it still does not: every extractor always runs in full, incremental, refresh and watch runs. An explicit assignment (the default list included) now prints one deprecation warning per process naming Woods 3.0 as the removal release. Woods' own defaults and a normal boot do not warn, and reading or assigning the option keeps working until then. Remove the line from your initializer. The configuration reference, initializer template and upgrade notes no longer promise a future selection feature.
- The `diagram` tool's `neighbourhood` flowchart declares each unit once with its label, the unit first, then draws the edges by id, and declares the `focus` class it applies (`classDef focus stroke-width:3px`). It used to repeat a unit's label on every edge and apply an undeclared class. This matches Woods Map's Graph text again, byte for byte, and still parses with the Mermaid GitHub renders.
- `domain_clusters` now pages its output. It returns the 20 largest clusters by default (`limit`, `offset`), in a stable order (member count, then name), and lists at most 50 members, entry points and boundary edges per cluster (`member_limit`) with `members_omitted`, `entry_points_omitted` and `boundary_edges_omitted` counting the rest. `total` is still the number of clusters, and the shared `completeness` object reports `total_matches` and `has_more`. Set `WOODS_DOMAIN_CLUSTERS_LIMIT` and `WOODS_DOMAIN_CLUSTERS_MEMBER_LIMIT` to change the defaults. Clusters are computed once per published generation and exact `min_size` and `types`, so paging does not recompute them. The Markdown and plain renderers show the page position and omitted members.
- `domain_clusters` seeds top-level model families and Packwerk packages; tooling namespaces no longer absorb models.
- **Graph change:** event units now depend on the classes that publish and
  subscribe to them, not on every constant those files mention. Each
  publisher file contributes `{type: :class, target: <owner>, via: :published_by}`
  and each subscriber file `{..., via: :subscribed_by}`, where the owner is the
  constant the file's autoload path governs (else its first class, else its
  primary module). `dependents` of an emitting class now reaches its events;
  the co-location `code_reference` edges from events are gone. Applies to
  ActiveSupport::Notifications, Wisper, and configured `event_patterns`.
  Re-extract to pick up the new edges.
- Label the symbolic HTTP edge `external_call`. Services and jobs that call HTTParty, Faraday, RestClient or Net::HTTP record an edge to the symbolic `http_api` target; its `via` was `code_reference`, which made it count as an unresolved constant reference. It is now `via: external_call`. The target and the reverse index are unchanged.
- Components and view templates now link to the JavaScript modules they name.
  `x-data="name"` / `x-data="name(...)"` resolves to the Alpine module
  (`via: :alpine_data`), each name in `data-controller="a b"` to its Stimulus
  controller (`via: :stimulus_controller`), and a custom element tag such as
  `<x-shipment-card>` to the Stencil component or defined element
  (`via: :custom_element`). The former dangling `:stimulus_controller` edges
  (`via: :html_attribute`) are gone: a name no module registers produces no
  edge and is listed in `metadata.unresolved_frontend_references`. An
  anonymous Alpine scope (`x-data`, `x-data="true"`, an inline object) names
  nothing and is not listed. Incremental
  runs re-run `js_modules` wholesale on any module change and re-run the
  components and templates only when a registered name appeared, moved or
  vanished.
- Behaviour change: a full extraction that cannot open a new payload directory now raises `Woods::ExtractionError` and leaves the published generation unchanged, instead of warning and writing the index flat into the output root (which is not atomic). Set `WOODS_ALLOW_FLAT_FALLBACK=1` to restore the flat fallback; it logs a warning when used.
- A full extraction no longer seeds its private stage with the previous generation's `flows/` documents.
  The run writes every flow document and index again and sweeps the rest, or removes `flows/` when `precompute_flows`
  is off, so the hardlinks were made only to be replaced.
  On the large testbed app (3,266 flow files) this removes about 1 second from a full extraction over an existing
  index.
- A normal `woods:extract` no longer forces a git history walk for `git_commits.json`.
  Every run, full or incremental, keeps the published table when it still records the same HEAD, indexed paths,
  window start, bounds and history rewrites (`GitCommitTable.current?`), and otherwise rebuilds the whole table.
  The table now records `history_rewrites`: `none` for a plain history, or a digest of the replace refs and grafts
  the walk honours (read as git reads them, including a set but empty `GIT_REPLACE_REF_BASE` and `GIT_GRAFT_FILE`),
  so adding, changing or removing one, or changing `GIT_REPLACE_REF_BASE`, rebuilds the table; when that state
  cannot be read, or changes while the table is walked, the run records `unknown` and the next run walks again.
  A table written before this field cannot say which history it describes, so the first run after upgrading walks
  history once.
  An unreadable table is rebuilt.
  A clean extraction (`woods:clean` first, or a fresh output directory) forces the walk.
- A full extraction now logs a progress line before each step after the request flows (`Writing dependency graph...`,
  `Writing skipped files report...`, `Building git commit table...`, `Writing manifest...`,
  `Publishing generation...`), and two between deduplication and dependents (`Annotating units...`,
  `Rebuilding dependency graph...`).
  The commit table's `git log -U0` walk could take seconds with no line naming it, so its time was read as part of
  the flows step.
  With `WOODS_PROFILE=1` the three steps that had no timing line now have one: `source accounting`,
  `flow withdrawal` (when `precompute_flows` is off) and `summary`.
- Type a GraphQL edge to a loaded plain class by what it is. With graphql-ruby loaded, a reference from a GraphQL file to a class under `Types::` that graphql-ruby does not own (a nested error or value class) is recorded as a `code_reference` edge typed `poro` (or `model` for an Active Record class) instead of a `type_reference` to a `graphql_type`.
- `woods:incremental` now says why a run became a full extraction: it lists each restart input that forced it (the first ten, then a count) with its source, a commit in the range, the working tree, or `CHANGED_FILES`. The default change set is unchanged: `git diff HEAD~1` compares the last commit's parent with the working tree, so it includes staged and unstaged changes to tracked files but not untracked files. That is now documented in `docs/INCREMENTAL_EXTRACTION.md` and in `rake -D woods:incremental`, and the task prints a note when an uncommitted change forced the full run. Set `CHANGED_FILES`, or commit or stash local changes, to keep them out (#948).
- Extraction does less work that grows with the size of the index.
  PageRank iterates over node positions instead of identifiers, which halves its time on a 10,000-unit graph
  (0.48 s to 0.22 s) and applies to every run that writes the graph; the scores are bit-identical.
  The source-input scan no longer resolves the path of each regular file:
  a file resolves to its own name under its directory's resolved path, and only a symlink is resolved on its own.
  Controller route info is rendered for the controllers a run extracts instead of for every route in the application.
  Measured on a 10,392-unit application, a one-comment `woods:incremental` run went from 13.5 s to 12.5 s;
  Rails boot, eager load and drawing the routes file remain 5.4 s of that.
- Lexical `codebase_retrieve` writes a matched unit's runtime metadata as one line of JSON per entry, without empty values, and leaves out framework callbacks that record no side effect, unless the query matched one (it says how many it left out; `lookup` still lists them). Pretty-printed in full, a model's metadata could take its whole share of the token budget and leave no room for its source. On the testbed's Canopy app the same 8,000-token answer went from 12 sources to 14 and the top model gained its source code.
- `recent_changes` adds a notice when the index's Git facts are `unavailable` or `degraded` (a shallow clone, a source archive), so an empty list is not read as "nothing changed".
- Explicit lexical retrieval (`WOODS_RETRIEVAL_MODE=lexical`) rebuilds its snapshot after a new publication much faster in a long-running server: it re-tokenizes only the units whose indexed text changed and reuses the rest from the previous build in memory. Answers are byte-identical to a cold build. Each unit file is now parsed once into frozen data shared by the index and its metadata store, which removes two JSON copies per unit and lowers resident memory. A new process's first query is unchanged in cost. Nothing is written to disk.
- `lookup` refusals for mixed evidence controls (`compact`/`outline` with `include_source: false` or `sections`, or `full` with `query` or `budget`) now carry a `hint` in `_meta` naming exactly the incompatible controls and how to recover. The refusals themselves, their text, `error_code` and `argument` are unchanged.
- A full `lookup` answer longer than 40,000 characters now comes in pages. A large model with its concerns inlined rendered to hundreds of thousands of characters (263,082 on one application), which could spend most of an agent's context on one unit. Nothing is dropped: the pages, in order, are the complete rendering, cut at line ends. Each page opens and closes with its position (`lookup page 2 of 7: characters 40001-79988 of 263082`) and says which `page` and `answer_id` to ask for next; `_meta.lookup_page` carries the same as data. A later page must name the `answer_id` its predecessor gave and is refused with `stale_index` when the unit has changed since (the index was republished between two calls), so pages of two versions are never joined. Set `WOODS_MCP_LOOKUP_MAX_CHARS` to change the limit (`0` turns paging off), or pass `max_chars` on a call. In the JSON response format the unit itself is paged, so every page parses and holds a readable part of it: `{"lookup_page": {...}, "unit": {...}}`. A value that fits travels whole; long source is cut at line ends and a long list between items, and `lookup_page.parts` says which lines or items a page holds. Merging the pages' `unit` objects in order (objects by key; strings and lists under the same key joined) gives the unit. A unit that fits is answered exactly as before. `evidence: "compact"`/`"outline"` keep their own `budget`.
- **Edge shape change.** Migration and database view units now point at
  `database_table` units instead of at a model name derived from the table
  name. A migration links every table it creates, alters, drops or references
  with `via: :migrates`; a view links each source table with
  `via: :view_source`. The `via: :table_name` and `via: :reference` model
  edges remain only where a model owns the table today, and they name that
  owner. A table the live schema no longer has gets no edge and is listed in
  the migration's `tables_unresolved`, so migrations for renamed or removed
  models no longer carry dangling model edges. Every table argument is read
  as a symbol or a string, with or without parentheses, including the new
  name of `rename_table` and both arguments of `add_reference` and
  `remove_reference`. Consumers that walked
  `table_name` edges from migrations to reach a table should follow
  `migrates` instead. Run a full extraction after upgrading.
- Behaviour change: `woods:notion_sync` no longer sends raw column default values to Notion. The Columns database Default Value property now says `Has default` (with the digest where the column carries one). Set `config.notion_export_column_defaults = true` to send values again; values sent under the opt-in pass through the credential scanner and any match is redacted. The next sync rewrites existing Default Value properties.
- Notion sync (`woods:notion_sync`, `woods:send` and the `notion_sync` MCP tool) and Unblocked sync
  (`woods:unblocked_sync`, `woods:relay` and the unblocked-sync skill) are deprecated and will be removed in Woods 3.0.
  They behave as before and print one deprecation line per process pointing at `woods:markdown`.
  Their guides now open with a deprecation notice.
- `woods:obsidian` and `woods:vault` are deprecated in favour of `woods:markdown` with `WOODS_MARKDOWN_OBSIDIAN=1`.
  They still export the Obsidian flavor to `<output>/obsidian_vault`, print one deprecation line per process,
  and will be removed in Woods 3.0.
- Stop emitting a dependency edge for a polymorphic interface name that is not a constant. `belongs_to :trackable, polymorphic: true` recorded a `polymorphic_interface` edge to `Trackable`, which names an interface and usually no unit. The edge is now emitted only when a loaded constant carries that name. Model metadata gains `polymorphic_interfaces`: the sorted names of every polymorphic `belongs_to` and every `as:` the model declares. Run a full extraction to replace the affected edges.
- `RakeTaskExtractor` parses with Prism instead of matching lines. A `task_dependency` edge now targets the task Rake would resolve from the enclosing namespace (`task build: :compile` inside `namespace :js` points at `js:compile` when that task exists) while `metadata.task_dependencies` keeps the names as written. `metadata.task_dependencies` and `metadata.description` merge every definition of a reopened task. A task whose name is computed (`task "sync_#{name}"` in a loop) is indexed when the Rake application of the extracting process loaded the file, with `metadata.name_source: "runtime"`; everything a file states literally is read from the file, so output does not depend on which process runs the extraction.
- Cache recent-change summaries per immutable generation and selected type bucket,
  avoiding repeated unit reads while retaining per-request reads for flat indexes.
- The source-reference pass now copies only the unit metadata it reads (associations, callbacks, filters, scopes,
  source contributors and the line map) instead of a JSON copy of each unit's whole metadata.
- `SECURITY.md` now says what counts as a vulnerability. A report that crosses a boundary Woods enforces
  (authentication, a write or eval capability, code execution, another client's data) gets a private fix, a patch
  release and an advisory. A report stays private while its impact is unclear. The supported versions table names
  2.1.x as the current line.
- Resolve constant references by one rule. Reference scanning (`LexicalConstant`) and GraphQL, model and concern edge targets (`ConstantPaths`) now share one lexical lookup that never triggers an autoload: a pending autoload is named by its registration instead of being loaded during extraction.
- `incremental_blast_radius_depth` now defaults to `:structural` (#946): an incremental run follows inheritance, include and extend edges to any depth and every other edge one hop, instead of the unbounded transitive closure. On a production app of about 11,400 units, a one-line non-leaf edit re-derived 440 units instead of 7,243 and took about half the time, with payloads equal to a full extraction on every change measured, including an STI root change that a depth of 1 got wrong. Nested `has_many :through` chains are reached through their `through_chain` edges, and flows within the flow assembler's depth are reassembled whatever the bound (#963). Set `incremental_blast_radius_depth = nil` to keep the previous unbounded closure, for example on a tree whose class hierarchy the graph does not record as inheritance edges.
- `test_support` units are excluded from retrieval by default, like `test_mapping`; pass `types: ["test_support"]` to opt back in.
- Emit a template's `view_render` edge only when the controller its directory
  names exists at runtime as an `ActionController::Base` or
  `ActionController::API` subclass. A mailer view directory links to its
  `ActionMailer::Base` subclass with a `:mailer` edge. Directories such as
  `shared/`, nested `layouts/`, or versioned API paths no longer produce edges
  to controllers that do not exist. This also removes those dangling edges
  from ERB templates.
- `woods_status` reports `worktrees` as a fixed-size summary by default: `{ scope: "other_checkouts", count:, by_state: { indexed:, unextracted:, missing:, unreadable: } }`, counting the linked checkouts other than the one the call describes (the launch checkout, or the one named by `root`). A machine with dozens of worktrees no longer pays one entry per checkout on every status call. The new `worktrees` argument takes `summary` (default), `list` (the previous per-checkout entries, served checkout included) or `none` (section omitted).

### Dependencies

- The MCP client test dependencies resolve `hono` 4.13.18 (was 4.13.13), clearing three moderate advisories
  (GHSA-4m76-xfj5-7975, GHSA-h7mg-cq63-vhpq, GHSA-3gg2-335m-rxc6) that failed `npm audit` in the MCP transports CI job.
  It is a development-only transitive dependency; the gem does not ship it.
- The MCP client test dependencies resolve `@hono/node-server` 2.1.8 (was 2.1.5), clearing two moderate advisories
  (GHSA-qv5m-9pm6-hqp3, GHSA-jpvv-r467-5p4w) that failed `npm audit` in the MCP transports CI job.
  It is a development-only transitive dependency; the gem does not ship it.

### Fixed

- A writer killed mid-run (a container restart, `SIGKILL`, an OOM kill) no longer blocks the watcher and every other writer until `LOCK_STALE_TIMEOUT` passes. `extraction.lock` now records the holder's host beside its pid, and a lock written on this host by a pid that no longer exists is stale at once. Locks from another host, or written before the host was recorded, are still judged by age, since a pid cannot be checked across namespaces. A rake writer that has to wait now says so once, naming the holder's pid, host and lock time (`Waiting up to 600s for the extraction lock held by pid 123 on web-1 since …`), instead of waiting silently.
- The ablation harness's per-call timeout no longer spends its whole TERM grace on a child that already died. The timeout interrupts the executor's own `Process.wait2`, so a leader that exited on TERM stayed a zombie, and a zombie still answers `kill(0)` for its process group: a `ruby -e 'sleep 30'` call with a 0.2 s timeout returned after 2.2 s. The owned pid is now reaped inside the same poll loop that probes the group, which returns as soon as the group is really empty while a TERM-compliant descendant of an exited leader still gets the full grace to shut down before KILL. A probe the kernel refuses with `EPERM` (seen on macOS) now counts as alive and runs out the grace instead of escaping `call` and aborting the whole ablation run with the process still running. On Linux the probe also reads the group's members from `/proc` and ignores the ones already in state Z, so a descendant the dead leader orphaned, which only init can reap, no longer keeps the group "alive" until init gets to it.
- Index the application channel base (#672). `ApplicationCable::Channel` was excluded by name, and the PORO sweep leaves channel classes to `ActionCableExtractor`, so the file produced no unit. It is now an `action_cable_channel` unit with `metadata.abstract: true`. A base defined outside the application's source is still skipped.
- Every admitted controller action now has an action chunk. A public `attr_reader` in a controller's own file is admitted as an action, as any public method defined there is, but it has no `def` body, so it got no chunk. Such an action's chunk now holds its declaring line and records `metadata.declaration_line`, so chunks map one to one onto `metadata.actions`.
- Omit action facts when Ruby's line-only source location can identify multiple
  bodies, including Proc-backed methods installed from another file and renamed
  Method objects. Compact definitions sharing a line with another definition,
  a block opening or a generated-method declaration are conservatively omitted;
  action names and ordinary definitions on separate lines remain available.
- Match generated declarations at their method-token source line, including
  multiline receivers and literal reflective calls with parenthesized targets.
- Per-action facts (W-7) now take a filter's applicability from the same computation that publishes its `applies_to` (W-8), so a filter whose `only` scope a `skip_before_action ..., except:` narrowed no longer contributes assigns, params or redirects to actions Rails skips it for. Stacked `only` scopes intersect and stacked `except` scopes union, as Rails evaluates them. Run a full extraction to refresh retained indexes.
- Applying an agent configuration plan no longer rolls a fully applied change back when only the recovery journal could not be removed afterwards. The journal is now marked committed once every file is replaced; a failure before that still restores the originals, while a committed journal left behind is removed by the next apply or `recover` (which answers `already_applied`) and is never restored.
- Preserve chained receiver calls and nested argument calls in the alternate AST parser adapter, including calls that pass a block.
- A route to an anonymous Rack class gets the same `app` name on every boot. Its endpoint was named `#<Class:0x...>`, an address that changes per process, so the route unit's metadata and source differed between two extractions of the same code. An anonymous class is now named after its nearest named superclass (`anonymous subclass of Object`), and a mounted anonymous module reads `anonymous module`.
- A class that descends from an application-defined serializer base (a class under `app/serializers` or `app/blueprinters` that has no framework serializer ancestor) is now published as one `serializer` unit. Placed in a path the unclaimed-Ruby sweep covers, it was also published as a `poro` unit. Incremental runs prune the duplicate the same way a full run omits it.
- Serializer extraction finds runtime descendants of application-defined
  bases (any class it admits from `app/serializers` or `app/blueprinters`), so
  method-only and DSL-only subclasses are indexed at any depth. Standalone
  classes under `app/serializers` named `*Serializer` are admitted without a
  superclass. Serializer units now record `metadata[:parent_class]`.
- The normalized AST, mostly its Prism adapter, no longer drops child expressions that Ruby evaluates.
  Flows, callback `operations`, method effects and method call graphs now see a call in a hash key, value or `**splat`.
  They also see calls in string and heredoc interpolation, a `yield` argument and a block-pass (`run(&Builder.build)`).
  Every later `rescue` branch, its exception list (`rescue *Errors.list`) and the `else` of a `rescue` are kept too.
  Block and lambda parameter defaults, `class << expr`, `def (expr).name` and `rescue => record.error` are kept too.
  So is the expression under a constant path (`builder::OPTIONS`).
  Both adapters now keep default parameter values (`def call(client: Client.new)`) in a `:parameter_defaults` child.
  That child follows the body statements, and flow operations list its calls ahead of the body.
  A file containing an empty `()` no longer fails to parse.
  An over-claim is removed: code that does not run where it is written no longer counts as run.
  In flows and callback `operations`, `hook = -> { NotifyJob.perform_later }` used to list an enqueue and lists none.
  The same holds for `lambda {}`, `proc {}` and `Proc.new {}` bodies and for a `defined?` operand.
  A lambda or proc literal no longer adds a `lambda` or `proc` call operation either.
  A method defined inside another no longer adds its defaults or body to the enclosing flow: they run when it is called.
  Only the receiver of a nested `def (expr).name`, which runs when the method is defined, stays in that flow.
  Method effects no longer read events, external calls or same-class calls there.
  Their job, mailer and service names still come from the method text, so a lambda body still adds those.
  An incremental run keeps the old operations, method effects and call graphs of every file it does not re-extract.
  Run a full extraction after upgrading to pick up the recovered calls.
- Concerns kept under an autoload-only root (`app/views` by default) no longer disappear after a Rails reload (#1040). The configured component-directory walk now finishes right after the eager load, before path dispatch or any extraction family reads the shared concern classification, so full, concurrent, incremental and refresh runs classify in the same load state. An unrelated edit followed by a reload and an incremental run used to drop those concern units and keep them dropped until a full extraction. The walk therefore runs for every application, where it used to run only when a component base class (`ApplicationComponent`, Phlex, ViewComponent) existed: an application without components that puts `app/views` on an autoload path now has the Ruby files there loaded on every run, as its eager-loaded directories already are. A directory no autoload path owns is still never loaded, and `component_paths: []` still walks nothing.
- The tolerant line scanner that names classes in source Prism cannot parse no longer takes quadratic time on a long line ending in `end`. Its block-opener test, `\b(do|def|…)\b.*(?<!\bend)\s*$`, backtracked to every earlier keyword; on Ruby 3.0 a 250 KB line took over two minutes. It is now three linear tests with the same answers.
- Refuse a root-relative glob whose brace alternation leaves the root, such as
  `{../shared,app}/**/*.rb`, as `../shared` already was.
- A bundle installed below the application root (`.bundle`, `tmp/bundle`, or any configured gem install directory) no longer counts as application source. Framework jobs and other gem classes found there are not published as application units. The check follows the gem install directories RubyGems and Bundler report, so an in-root engine or `path:` gem still counts as application source.
- Caching extraction no longer reports `ActiveRecord::Base.cache do`, another receiver call named `cache`, or an app method named `cache` in a controller or model as fragment caching. Fragment caching is read from view templates only, and only for a call with no receiver.
- `CachingExtractor` no longer reports a `cache_key` or `cache_version` call for a bare identifier passed to another cache call, such as the local in `json.cache! cache_key do`, `<% cache [cache_key, 'v1'] do %>`, or `Rails.cache.fetch(cache_key)`. A receiver call (`record.cache_key`) still counts there, and an implicit-self call anywhere else (`"#{cache_key}/x"` in a model) still counts. `cache_key_with_version` is now counted; the word boundary previously rejected it.
- `CachingExtractor` reads each cache call's own arguments with Prism, so `metadata.cache_calls[].key_pattern` is now filled for ERB, HAML, and jbuilder fragment caches (`cache [record, "v2"] do`, `json.cache! [widget, 'v2'] do`), not only for `Rails.cache.*`. Keys keep interpolation, brackets, and multi-line arguments whole (up to 120 characters), and `cache_if`/`cache_unless`/`cache_if!` take the key after the condition. A new `options` field records literal `expires_in`, `race_condition_ttl`, `if`, and `unless` values. `ttl` no longer carries a trailing ` do` or loses a closing parenthesis. ERB and HAML `cache_if`/`cache_unless` blocks are now detected as fragment caching.
- `CachingExtractor` reads the key, TTL, and options of a cache call that sits inside a larger expression, such as `<%= Rails.cache.read(key) || fallback %>` in an HTML attribute, `<% elsif Rails.cache.read(key).present? %>`, a ternary, `&.`, `&&`, or a chained block. Those calls previously reported `key_pattern: nil`.
- `CachingExtractor` ignores cache calls inside comments: Ruby `#` and `=begin`/`=end` in `.rb` and `.jbuilder` files, ERB `<%# ... %>` and `<% # ... %>`, and HAML `-#` silent comments (with their indented block) and `- # ...` lines. A commented-out call no longer counts toward `cache_calls` or `cache_strategy`, and a file whose only cache calls are commented out is no longer a caching unit.
- `CachingExtractor` scans in linear time. The fragment-cache pattern rescanned the rest of a line from every `cache` token, which is polynomial on Rubies without regex memoization: a single 300 KB line of repeated `cache ` took 77 seconds on Ruby 3.0. It now reads tokens (backslash pairs, quoted strings, single characters) and stops each scan at the next `cache` token outside a string. Checking bare `cache_key` arguments against cache call ranges is a binary search rather than a scan of every call, and every scan works in byte offsets: a character offset on a UTF-8 string is counted from the start of the string, which made 50k key-method calls in one file take 11 seconds.
- A fragment cache key whose string mentions `cache` (`cache [record, "cache me"] do`) is read as one call at the outer `cache`, and a `cache ... do` inside another cache call's arguments (`Rails.cache.fetch([id, "cache me do"])`) is no longer reported as a fragment cache.
- `CachingExtractor` reads source files as UTF-8 whatever the process locale. Under a POSIX locale (`LANG=C`), a file containing any non-ASCII character was read as US-ASCII and its caching unit was silently dropped.
- The caching extractor detects a `Rails.cache` call written without parentheses. `Rails.cache.fetch "k" do`, `Rails.cache.exist? :k`, and the other store methods matched only when a `(` or `[` followed the method name, so a command-style call was never recorded. A first argument on the same line now counts too.
- Keep callback column-write detection linear on adversarial source.
  `update_column` followed by a long run of spaces, and `update_columns(`
  repeated without a closing paren, each took time quadratic in the method
  body on Ruby 3.0 and 3.1. A source nested too deeply to parse is now
  treated as unparseable instead of raising `SystemStackError`.
- Model callback `side_effects` now describe the method body Ruby runs for the callback.
  A method defined twice in one class reported the first definition, which Ruby discards.
  A method a prepended module overrides reported the class's own body.
  A same-named method in a class earlier in the model file could be read in place of the model's.
  The analysis now maps the method's `source_location` into the model file or a concern and reads the def there.
  When several defs of the name start on that line, the one at the column Ruby compiled the method at is read.
  On a Ruby that reports no column, the owner's def is read; of several, the last one of a statement list.
  Defs in exclusive branches (`if`/`else`, `case`, a ternary, `&&`, a modifier `if`) are then `unsupported`.
  If no def can be told apart, the callback is `unsupported`, never another def's effects.
  When that body calls `super`, the body `super` reaches is read too, its operations after the first body's.
  A callback whose body, or a body its `super` reaches, lies outside those files is `unsupported`.
  A definition of the same name no longer stands in for it.
- Proc and lambda labels (model and mailer callback filters, controller filters and conditions, validation options, mailer defaults) no longer publish an absolute path for a callable defined outside the application. The lambda `dependent: :destroy` registers carried the host checkout's bundle path, so an index differed by machine and leaked local paths. A gem file is now named by its gem directory (`#<lambda activerecord-7.1.6/lib/active_record/associations/builder/association.rb:93>`, or `rails-<sha>/…` for a Bundler git checkout), a `path:` gem by its loaded spec, a standard-library file as `ruby/<path>`, and any other file by `external/<basename>`; application files stay root-relative. Re-extract to refresh the labels.
- A model callback's `side_effects[:jobs_enqueued]` now names each job the way Ruby resolves it inside the class that defines the callback, matching the model's enqueue edges. `PingJob.perform_in(...)` in a callback of `Fleet::Shipment` used to be recorded as `PingJob`; it is now `Fleet::Shipment::PingJob` or `Fleet::PingJob`, whichever is loaded, and stays as written when neither is.
- Model callback operations (`metadata[:callbacks][].side_effects[:operations]`) now report the line in the file the callback body lives in, plus that file. A callback defined in a concern was numbered in the analyzer's joined model-and-concern text, so its lines ran past the end of the model file and named no file. A model-defined callback reports the model's file; a concern-defined one reports the concern's file and line; a body read from outside the application root reports neither rather than a wrong line.
- A callback's `services_called` and `mailers_triggered` are now resolved in the method's lexical scope, as `jobs_enqueued` already was, so each name agrees with the model's own dependency edge to that class.
- A relative partial rendered from a directory no controller owns now resolves through the pages that render it. `shared/_navigation` rendering `"account_head"` is found by Rails through the view prefixes of whichever controller renders the page, so `ViewTemplateExtractor` takes the owners (controllers or mailers) that reach the template through render edges and layouts, and resolves the name through each owner's prefixes. When they agree on one file the `render` edge targets it. Otherwise no edge is recorded and the name is listed under `metadata.unresolved_partials` as `{ kind: "caller_prefix", name:, candidates: }`. A relative partial with no file anywhere no longer leaves an edge to a template that does not exist. `render template: "layouts/<name>"` now records a `render` edge to that template, so a layout that renders another layout carries its controllers' prefixes through to the partials the inner layout renders.
- Resolve test navigation on the hosts a spec names or inherits: literal `host!` arguments and host-shaped literals in a file that calls `host!`, configured helper literals, and, for feature and system specs only, the literal Capybara support host. A file naming several hosts exercises every route one of them decides, redirect routes are candidates, a matching subdomain constraint beats an unconstrained route, and a request whose host is unknown stays ambiguous instead of falling to a single route.
- Slice a source line longer than 100,000 characters when the chunk ceiling
  is itself above 100,000. The slicer built a `.{1,N}` pattern, which the
  regex engine refuses for `N` over 100,000, so embedding such a unit raised
  `RegexpError`.
- Point `extend` edges at the mixin that owns a `ClassMethods` module. A model extending `Mixin::Persistence::ClassMethods`, or the implicit `ClassMethods` of a concern's `class_methods do` block, recorded an edge to `…::ClassMethods`, which is never a unit. The edge now targets the owning module, and a concern's `extend ClassMethods` of its own module records no edge. A module whose `ClassMethods` live models extend is now discovered as a `concern` unit wherever the application declares it, including a file under `config/initializers/`. Run a full extraction to replace the affected edges.
- A reference that appears only in a comment no longer produces a dependency edge. Every shared scan reads its source through `Woods::Extractors::CommentBlanking`: the model, service, job, mailer, navigation, and form scans of `SharedDependencyScanner`, `ReferencePatterns` (which `CallbackAnalyzer` and `JobExtractor` also use), the partial and route-helper scans of view templates, the interactor, API client, HTTP, and Redis scans of `ServiceExtractor` and `JobExtractor`, the configuration-file reads of `ConfigReadScanner` (`config_file` edges), the token fallback `ConstantPaths` uses for source Prism cannot parse, the request and host reads of `TestRouteResolver` (a trailing `# visit widgets_path` or a commented `host!` no longer decides a test's route edges), and the declaration and usage scans of `TestSupportCatalog` (a shared example, matcher, or helper named only in a comment is neither a `test_support` name nor a `test_support` edge; the published source keeps its comments). Ruby comments are found with Prism, so `=begin`/`=end` blocks are covered, and a `#` in a quoted string or an interpolation is still read as code. Heredoc text is prose as well: the YAML, SQL, or markdown body of a heredoc (such as a component's `translations <<~YAML`) no longer produces an edge, while a `#{...}` interpolation inside it still does. A heredoc whose body is Ruby is read whole: one tagged `RUBY` or `RB`, and one passed to `class_eval`, `module_eval`, `instance_eval`, or `eval`. Templates use their engine's comment forms: ERB `<%# ... %>` and `<% # ... %>`, HAML `-#` blocks and `- # ...` lines.
- A compact class or module declaration inside its own namespace module is named as Ruby names it.
  `module Billing; class Billing::Invoice` was published as `Billing::Billing::Invoice`, a constant that does not exist.
  A qualified declaration's first constant is now read as the innermost module's own constant when the file declares
  it, else as an enclosing module of that name.
  Otherwise the declaration stays nested, since a nearer constant may come from another file:
  `module Billing; class Invoice::Line` stays `Billing::Invoice::Line`.
  A declaration written `class ::Billing::Refund` is now read, with its body, instead of skipped.
  Source-named units (services, POROs, libraries, concerns and the other source-derived types) take the new names.
  So do method table owners, `lookup Owner#method` on any unit whose source is written this way, and the self-map.
  The mixin scan of concerns, mailers and components (their `include`, `extend` and `prepend` calls) changes too.
  It read a nested prefix as a sibling or top-level module the file declares:
  `class Invoice; end; module Billing; class Invoice::Line` was `Invoice::Line` there, and is `Billing::Invoice::Line`.
- Component discovery asks the owning Zeitwerk loader (`cpath_expected_at`) for each file's constant before falling back to `camelize`, so a component named through an inflection (`api_card` => `APICard`) under an autoload-only `app/views` root is loaded and indexed in both the Phlex and ViewComponent families; a file whose expected constant resolves to nothing is now counted as unresolved and logged with the constant that was expected, instead of passing silently.
- `MailerExtractor`, `ViewComponentExtractor`, and `PhlexExtractor` read source files as UTF-8 whatever the process locale. Under a POSIX locale (`LANG=C`), a mailer or component whose source contained any non-ASCII character was read as US-ASCII and silently dropped.
- `ViewComponentExtractor` and `PhlexExtractor` sort `metadata.public_methods` and emit units in component-name order, so repeated extractions of an unchanged app produce identical output.
- Component extraction no longer emits a Phlex or ViewComponent class object that a Rails reload left behind. The previous object stays in `descendants` under the name its replacement now holds, so a wholesale component re-run after a reload could publish the stale class's metadata.
- Phlex and ViewComponent `render` edges now name the component unit they reach instead of the name as written. A target is resolved the way the running app resolves it: `render TierGrid.new` inside `Billing::V2::ManagePage` targets `Billing::V2::TierGrid`; a Phlex Kit call (`Header(title: "x")`, `Ui::Header(...)`, or `menu.NavItem(...)` on a block argument) targets the Kit's component. An aliased constant (`Card = Ui::Card`) targets the component it names. Lookups read loaded constant tables only, so nothing is autoloaded.
  A helper call (`form_with`, `t`, `render partial("x")`) no longer produces a `render` edge. A capitalized render that names no component class produces no edge and is listed in the new `metadata.unresolved_renders` as `{ name:, reason: }`. Re-extract to replace the stored edges. A render of a component class the application does not define (a gem's component) produces no edge either and is listed in `metadata.external_renders` as `{ name:, gem: }`.
  Slot declarations resolve the same way: `renders_one :header, HeaderComponent`, a string class name, the component a lambda slot builds, and each entry of a `types:` hash produce a `slot` edge to the unit, on Phlex components as well as ViewComponents. A slot that names no component is listed in `metadata.unresolved_slots`.
  A ViewComponent's sidecar templates (ERB and HAML, beside the component file or in its sidecar directory) are now read for renders and Kit calls, and those edges belong to the component unit. A template is evaluated in the component class, so a constant in it is looked up from that class alone.
  Controller units resolve `render RowComponent.new` the same way, from the controller's lexical scope, and carry `metadata.unresolved_renders` and `metadata.external_renders` too. The old scan only saw names ending in `Component`.
- The path-free container entry no longer serves a session in a linked worktree the mounted checkout's index when
  no mount map is set. It hands the server what the session's checkout is, with no path in it
  (`--client-identity main|linked:HEAD:branch`, `WOODS_MCP_CLIENT_IDENTITY`), and the server refuses a different
  worktree kind, HEAD or branch with the mismatch message, naming `WOODS_MCP_CLIENT_ROOT_MAP` and
  `--allow-mismatch`. A session in the mounted checkout still starts, with or without uncommitted changes.
  An identity that agrees is reported as agreeing (`client_identity_agrees` in `woods_status`, and the warning),
  and one with neither HEAD nor branch, as sent from outside any git checkout, counts as no identity.
- Model event flows (`Post@create`) now treat a callback that an inlined concern defines as application code. Before, the model's `source_code` carried the concern only as a comment block, so such a callback was marked `unexpanded: "not defined in the unit"` like a framework callback. The operation now names the concern in `defined_in`, and the flow expands it in the concern unit (`Taggable#normalize_tags`). This was found by Woods Map's M3 check of its Lifecycle diagrams against flow documents.
- Models and controllers now record each inlined concern in `metadata.inlined_concerns` by its full name (#955). The name was demodulized, so `include Canopy::MoneyColumns` was recorded as `MoneyColumns` while the concern's own unit, and the model's `include` edge, are `Canopy::MoneyColumns`. Every lookup from a model to its inlined concerns missed a namespaced one: flow assembly did not find a callback the concern defines (it was marked `unexpanded`), the lifecycle diagram counted that callback as a framework one, and source evidence did not find the concern's display block, whose header already carried the full name. Two concerns with the same short name in different namespaces were also recorded identically. The inlined source itself was already correct. Controllers had the same demodulized names and are fixed the same way.
- Concurrent extraction no longer drops a second database's tables when that database's pool is small.
  Workers were sized by the default pool alone.
  A worker then waited out `checkout_timeout` on the second pool, and its table listing came back empty.
  The worker count now follows the scarcest writable pool.
  With no free connection, the extractors run on the calling thread.
  A full run now refuses when a schema read fails on a database the same run could otherwise read.
  That is a checkout timeout or a failed connection on a pool that answered another of the run's queries.
  A refused statement counts too.
  So do the index and foreign key reads for a model's schema header, which still show as unknown.
  It raises `Woods::ExtractionError` naming the extractors, and the previous generation stays active.
  A database no read in the run reaches is published and warned about, as before.
  That covers no connection, no database, and a pool held elsewhere for the whole run.
  Queries of other application threads do not count as the run's reads.
- `config.concurrent_extraction = true` no longer corrupts source-reference analyses or exhausts the database pool. Every extractor thread shared one `SourceReferences::MemoCollector`, whose underlying `Collector` keeps the record it is building in instance state, so two threads parsing at once interleaved each other's declarations and references; the memo now serializes its parses. The run also started one thread per extractor (42) against the ActiveRecord pool (5 by default), so schema-reading extractors could wait out `checkout_timeout`; threads are now a bounded pool no wider than the connections free when it starts (a connection the calling thread already leases doesn't count), each worker holds a connection only while an extractor runs, and with none free the extractors run on the calling thread. The flag stays off by default.
- With `config.config_file_values = true`, a key set beside a YAML merge key (`<<: *default`) now publishes its own value instead of the merged default, whichever side of the merge key it sits on. The merged default no longer adds a second entry for the same key.
- A large YAML file no longer loses `top_level_keys` and `environments` in its `config_file` unit once the key walk spends its visit budget. The top-level and environment pass now has a budget of its own.
- Record Gemfile declarations as Prism-parsed gem metadata instead of dependency edges, and restrict configuration constant edges to application-owned source.
- Exclude Git-ignored and untracked configuration, route, YAML and generator sources from full and incremental indexing; report skipped paths and mark the manifest when Git filtering is unavailable.
- Controller action chunks now cover exactly the admitted actions in `metadata.actions`. Chunks were still built from every Rails `action_methods` entry, so gem DSL readers and setters, unrouted mixin helpers, gem-inherited actions and public framework methods (such as `run_callbacks` on a Metal controller with callbacks) each got an `:action` chunk. Controller chunk counts fall to the admitted action count.
- Resolve a relative view partial (`render 'show'`) through the rendering
  controller's runtime `_prefixes` when the template's own directory has no
  such partial, then through `application/`, as Rails does. Incremental limit:
  changing a controller's superclass does not re-extract the templates under
  it; edit the template or run a full extraction.
- Controller extraction no longer publishes a reloaded controller's previous class. A reload leaves the old class object in `ActionController::Base.descendants` under the name its replacement holds, and on Rails 6.0/6.1 the extractor could publish that stale class instead of the live one, so a filter added to a base controller disappeared from a full extraction while an incremental run kept it. Discovery now skips a class its name no longer resolves to, as component and job discovery already did.
- Retarget resolved controller render edges when a Ruby edit outside component directories changes a component constant, selecting controllers individually and preserving qualified ancestor matching.
- A `generation.json` that exists but cannot be read or is malformed now stops every writer instead of reading as "nothing published". Readers already refused such a marker, but extraction, `woods:refresh`/`woods:incremental`, the watch daemon's runs, the self-map writer and `woods:seed` treated it as generation 0: they staged generation 1, replaced the retained `payloads/gen-1` and moved the number backward. They now fail with an error naming the marker and leave every payload and the marker itself untouched, even with `WOODS_ALLOW_FLAT_FALLBACK=1`. A missing marker still starts a new index at generation 1.
- `frequency_human_readable` no longer misdescribes two cron shapes. A weekday list that repeats a day (`0 0 * * 0,7`, where 0 and 7 both mean Sunday) read "weekly on Sunday and Sunday"; each day is now named once. An hour step that does not divide the day (`0 */15 * * *`, which fires at 00:00 and 15:00, gaps of 15 and 9 hours) read "every 15 hours"; it now lists the hours it fires at, or falls back to the raw expression when there are too many to list.
- Resolve a rendered view partial to the template file that exists under any
  registered engine, preferring the renderer's format. A partial rendered across
  engines no longer becomes an edge to a nonexistent `.html.erb` identifier.
- A Ruby file under a declared source root (`woods-extract --source-root PATH`, the manifest's `extra_roots`) is now incremental input everywhere a change is classified: the launcher, `woods:hook_refresh` and the plugin hook, `woods:incremental` and the watch daemon (which no longer depends on an `app/` edit sharing the batch). An incremental run that consumes such a file refreshes its declared-scope identity so `woods:source_status` returns to `current`, and the hook task prints one stderr line naming any Ruby path it dropped and the roots it knows. Previously a declared-root edit was dropped with no output.
- A constant described inside a `module` block in a spec is resolved as Ruby resolves it: through the file's lexical nesting, innermost scope first, against the loaded constants. `module Nested; describe AssignPositions do` targets `Nested::AssignPositions`; `module Spree; describe Spree::Order` targets `Spree::Order`, not `Spree::Spree::Order`; and `module SpecHelpers; describe Widget` targets a top-level `Widget`. The nesting is prefixed only when nothing loaded resolves.
- Repeat extractions now publish byte-identical controller units. Lists the controller extractor derived from reflection or a Set are sorted: `actions`, the keys of `action_sources`, `inherited_gem_actions` and `routes`, each filter's `only`/`except` lists, action chunks, and included concerns (which also fixes the order concerns are inlined into `source_code`). The filter chain keeps execution order and each action's routes keep route-table order. Every unit's `dependents` is serialized sorted by identifier then type, on the full path and when an incremental run rewrites it, so the two paths no longer differ in `dependents` order.
- Each per-type `_index.json` is now sorted by identifier, in full and incremental runs alike. Previously its order followed discovery order, so the tail of `jobs/_index.json` differed between two identical full extractions.
- A direct `Extractor#refresh`, `#extract_changed` or `#extract_all` call no longer publishes over a generation another writer published while it ran. Such a call builds its stage without the lock and takes the lock only to publish; it used to renumber its stage to the generation after the current one, so a stage seeded from generation 1 could go live as generation 3 without generation 2's changes. It now keeps the number it staged under and refuses with `generation moved to <n> during publication (expected <m>)`, removing its stage and leaving the newer generation active. Rake tasks, the watch daemon, the MCP operator tools and `Woods.extract!` hold the lock for the whole run and are unaffected.
- A file with no commit in the 365-day history window is published as `change_frequency: dormant`, not `new`.
  `new` now means the commit that created the file is inside the window.
  A long-committed file nobody touched for a year read as `commit_count: 0`, no contributors and `new`,
  which looked like a file that was never committed.
  Retrieval ranks such a unit as dormant; run a full `woods:extract` to replace labels already published.
- Record a unit's `(target, via)` dependency pair once in the published dependency graph, however many times the unit emits it; two edges that differ in a relationship attribute such as `through` stay separate. A GraphQL unit whose extractor already guessed a `code_reference` edge gained a second entry for the same pair from the verified reference pass, and `dependents` counted it twice; the pass now skips a pair the unit already carries, and graph registration keeps the first occurrence of any repeated pair (#655). A full extraction's `dependents` collapses the same pairs, so a target reached under two unit types (a model named `*Service`) is listed once in both modes.
- Per-directory eager loading now skips a directory the autoloader does not manage, such as `app/mailers` created after boot, with a warning. It used to abort the run with a `Zeitwerk::Error` once the full eager load had hit a `NameError`.
- Edge evidence no longer calls two kinds of edge `verified` when only the target's existence was checked. A
  model's `polymorphic_interface` edge (the association name camelized, kept when a constant of that name exists)
  and an `external_consumer`'s `reads_table` and `writes_table` edges (an operator's declaration, kept when the
  table is in the live schema) are now `static`. docs/MCP_SERVERS.md also states the known false positives of
  route-helper and `view_render` edges, which stay `verified`.
- `woods:embed` applies the documented `:in_memory` fallback for an unset `metadata_store` or `graph_store` before it records `woods.json` and now always writes the metadata dump, so the packaged Index server boots semantically from such an index instead of failing on blank store types. Blank store types in snapshots written by earlier runs are treated as unset, and a snapshot naming a store adapter the gem cannot build fails with a one-line `BootstrapError` instead of a backtrace.
- `woods:embed` and `woods:embed_incremental` now write `woods.json` for a pgvector or Qdrant index.
  Before, they stored every vector but wrote no snapshot, so the packaged MCP server booted pattern-only.
  It now boots in semantic mode with only `WOODS_PG_URL` or `WOODS_QDRANT_URL` set.
  The vectors stay in the backend.
  The promoted dump holds `woods.json` and, when metadata is in memory, `metadata.msgpack`.
  Connection URLs, passwords and API keys are never written to it.
  An incremental run that changed nothing writes no new dump, unless no current snapshot exists yet.
- Template detection outside `ViewTemplateExtractor` now recognizes HAML and jbuilder as well as ERB. `CachingExtractor` scans `.haml` and `.jbuilder` views (and recognizes jbuilder `json.cache!` blocks), and incremental runs dispatch those views to it. `MailerExtractor` records `.haml` and `.jbuilder` mailer templates, and `ViewComponentExtractor` detects HAML, jbuilder, and Slim sidecars in the sidecar-directory form. The shared list lives in `Woods::Extractors::TemplateExtensions`, derived from `ViewTemplateExtractor::ENGINES`.
- A Ruby `#` comment on its own line inside a multi-line ERB code tag is now blanked like a `<%#` comment, so a commented-out cache call or render there no longer counts as a call or an edge.
- `woods:evaluate` no longer reports unit precision as token efficiency. Each retrieval source now carries the estimated `tokens` of the text rendered for it (the truncated text when a unit was cut to fit), `token_efficiency` is the share of the context's `tokens_used` spent on expected units, and the old number survives as the new `unit_precision` metric (`mean_unit_precision` in aggregates and thresholds). When sources carry no token figure the score falls back to unit precision, and the per-query and report-level `token_efficiency_basis` fields say which basis produced it. A lone expected unit that rendered 50 of 8,000 tokens used to score 1.0 and now scores 0.00625. A thresholds file (`EVAL_BASELINE_FILE`) that gates on `mean_token_efficiency` was calibrated against the old unit-count number and will now fail: move that threshold to `mean_unit_precision`, or re-baseline it against the rendered-token share.
- Normalize `event_paths` entries such as `./lib`, `lib//events` and `.`, so an incremental run
  re-runs events for the same roots a full extraction scans.
- Keep method effects and action facts within their resolved source definitions,
  including same-line methods, aliases, nested definitions and receiver-changing
  blocks. Dynamic render targets retain source evidence, and splatted
  `params.expect` arguments no longer interrupt extraction.
- Refresh inherited mailer callback facts after parent or concern edits through
  app-owned inheritance edges. Run a full extraction once after upgrading to
  populate these edges in retained indexes.
- Preserve protected-field SQL refusals for legal PostgreSQL relation aliases
  while retaining unaliased ON/USING and MySQL STRAIGHT_JOIN column projections.
- Factories declared with `parent:` or nested in another factory now model the parent's class, across files, and a leading `::` on `class:` is dropped, so `factory_for` edges point at the real model.
  A nested factory also records its enclosing factory as `parent_factory`.
- Factory options are read from the parsed `factory` call: options on continuation lines, hash-rocket options (`:parent => :page`), and `aliases` combined with other options are all honored, and a `factory` inside a string or comment is no longer a definition.
  Factory units record `aliases`, and a parent named by alias links to the factory that owns the alias.
- Controller filters now record where they were declared, and the before filters in a request flow report that line and file. `metadata[:filters]` entries gain `line` and `file` when the site can be known: a proc filter's own source location, or the first `before_action`, `around_action` or `after_action` declaration of that kind (including the `prepend_`/`append_` forms) naming the filter in the controller or an app-defined ancestor, in method resolution order. A filter no app source declares, such as one a gem adds, keeps no site rather than a guessed one.
- Request flows now follow the action body Ruby dispatches, which `action_sources` records.
  A prepended override was skipped for the controller's own definition of the same action.
  A body that calls `super` continues, at each call, into the definition Ruby reaches from it.
  The continuation keeps statement order and sits inside the branch or transaction that holds the call.
  The controller extractor records that definition, one hop, as `super_source` in the action's `action_sources` entry.
  It can be another prepended module, the controller's own body, or a base controller's.
  Without that record, the flow stops at the call and shows it as an unresolved `dynamic_dispatch` of `super`.
  Of two definitions of one action in one owner, the later one is read, as Ruby runs it, even on one line.
  Of definitions in exclusive branches of one line, the one Ruby compiled is read.
  `action_sources` records the column at which its `def` starts, as `column`.
  An action whose recorded body no indexed unit holds shows only its filters, not a shadowed local body.
  Precomputed flows (`precompute_flows`) and `trace_flow` change alike.
- Request flows now include the calls in an `if`, `unless`, ternary or `case` predicate, emitted ahead of the conditional at its own level. `if @widget.save` is the side effect of a typical create action, and dropping it left an action's flow with only the conditional and its responses. Calls inside branches, blocks and transactions were already reported; calls nested in another call's arguments and `.new` remain excluded by design, with enqueues in arguments still reported.
- Flows now follow rooted calls and no longer send a call on a top-level constant into an app class that shares its short name (#967). A rooted call such as `::Billing::Invoice.create!` was recorded with its leading `::` and then never resolved, so the step silently dropped out of the flow. A rooted name now matches its exact unit, from the graph or from disk, and never a unit of the same short name in another namespace. With `precompute_flows` on, a single-segment call target (`I18n.t`) that matches exactly one app unit by short name (`Lint::I18n`) while the booted app already defines a top-level constant of that name is now marked ambiguous, naming both candidates (`::I18n` and `Lint::I18n`), instead of expanding the app unit. The check reads `Object.const_defined?(name, false)` and never autoloads. The precompute publishes its verdicts in `flows/top_level_constants.json`, so `trace_flow` assembling a flow on demand without Rails reaches the same answer. Indexes without that file resolve as before. An incremental run that changes the verdicts (for example by adding `Lint::I18n`) reassembles every carried flow that calls a receiver whose verdict changed, so stored flows match a full run and an on-demand `trace_flow`. Some flows get shorter where a step becomes ambiguous. This is still a static approximation, not Ruby's lexical constant lookup.
- Request flows no longer expand FactoryBot factories as callees. A lowercase receiver (`shipment.dispatch!`) used to resolve by name to the factory of the same name and appear as a `factory` step in controller flows. A flow callee now has to be a constant-shaped receiver (`Ledger`, `Billing::Ledger`), and a unit that exists only for the test suite (`factory`, `test_mapping`) is never a callee.
- `trace_flow` expands an enqueued job by the `perform` it runs. A step such as `NotifyJob.perform_later(...)` was looked up by `perform_later`, which a job never defines, so the job step reported no operations. `perform_later`, `perform_async`, `perform_in`, and `perform_at` now all expand the job's `perform`.
- A flow or callback operation for a call laid out over several lines now reports the line where the method is named (`Homepage` / `.fetch_banner(...)` reports the `.fetch_banner` line; an implicit `.()` call reports its dot), not the line the expression starts on. When the two differ the operation also carries `statement_line`, the line the call starts on. Operations on one line are unchanged.
- Request flows and callback operations keep a call negated with `!` or `not`. `return self if new_record? || readonly? || !buffered_data_present?` used to drop `buffered_data_present?`, because the negation is a `!` call whose receiver was never walked.
- Flow assembly now follows `Const.new.method` calls into the named unit. `PaymentProcessor.new.process(order)` and `Billing::Gateway.new.charge(order)` previously produced no service step, because the `.new` receiver did not match a constant. Flows from `woods:extract` with `precompute_flows` enabled, and `FlowAssembler` output generally, gain the steps for these services; flows for existing apps can therefore grow on the next extraction. The recorded operation target is unchanged.
- Request flow operations now report the line in the file a reader opens, plus that file. Lines used to be counted in the unit's annotated `source_code` (route, filter and schema headers, inlined concern blocks), so an operation on line 37 of a controller could be reported as line 399. Extraction now records `metadata[:source_line_map]` for a unit whose annotated source moved its lines, and only for those units, so every other unit serializes byte-identically. Every flow operation gains a `file` key; an action defined in a concern reports the concern's file and lines, and the markdown flow shows `file:line` for an operation read from a file other than its step's.
- An incremental run no longer rewrites every flow-bearing controller in its blast radius when nothing in the controller changed (#994). The unchanged check compared the published `metadata.flow_paths` against a fresh unit that never has it yet, so those controllers were written again with only `extracted_at` different, and `Re-extracted N affected units` counted them. With `precompute_flows` on and a published flow family, the check now leaves the annotation out. The flow refresh still takes each retained controller, and rewrites it, and counts it, only when its flow annotation really changes. With the gate off, or no published flow family, the annotation is compared as before.
- A child process forked inside a running watch daemon, for example by a host callback during start-up catch-up,
  no longer acts for the daemon.
  The child unwound the same run, so it published status under its own pid, wrote `watch_pending.json` and, with
  a claim lease, removed the daemon's claim; `woods:watch_status` then read the live daemon as stopped.
  The status record, the pending paths and the claim now belong to the process that started the run.
  In a child the daemon writes none of them and does not take the claim for its own.
- A child forked during `woods:seed`'s incremental run no longer finishes the seed.
  It used to promote the half-built `<output>.seed-<pid>` directory, fall back to a full extraction, or remove the
  directory, and the parent's seed then failed.
  The child now leaves the seed to the process that built it.
- A model whose table is absent and that subclasses another model (such as a framework model the application never installed) no longer fails extraction with a logged error. Rails decides `descends_from_active_record?` from the table's inheritance column and raised; the extractor now answers from the class tree, extracts the model with `table_exists: false`, and no longer marks the models extractor's consumption unverified, which had kept source freshness from ever reaching `current`.
- `woods_status` source freshness no longer recommends `fresh_capture` when the recorded source root is not a
  directory where the server runs (an index extracted in a container and read on the host).
  The state stays `unknown` and the reason stays `source_root_unavailable`.
  The recommendation is the new `map_source_root`, and `root_advice` gives the remedy as text:
  launch the server where the root exists, or set `WOODS_SOURCE_ROOT` to the path of the same checkout on this
  machine.
  The SessionStart hook prints the same advice.
- A routed action a controller inherits from a gem controller (an app sessions controller that subclasses an authentication engine's and adds no `create` of its own) is no longer reported as `missing_action` in `unresolvable_routes`. The controller unit records such actions in `metadata.inherited_gem_actions` with the gem owner, and the graph node carries their names; the gem bodies are still not admitted as actions, chunks, or flows.
- Runtime job discovery skips a class whose definition site does not
  declare it, such as a worker built with `Class.new` and `const_set` by a
  generator module. Such classes previously became `job` units carrying the
  generator file's path and source.
- Preserve accurate Git-enrichment coverage when incremental publication retains multi-source libraries from an older index. Count their existing contributor facts as retained, including an explicit zero when history is absent, and preserve unchanged retained facts if Git becomes unavailable. Pin each extraction's history walk, commit table, manifest branch/SHA and Git summary to one capture so a concurrent HEAD move cannot relabel earlier facts. A failed capture remains unavailable for that run; a subsequent run resolves Git again. Follow-up to #899.
- Woods' git reads no longer take the checkout's index lock.
  `woods_status`, extraction, worktree routing and seeding, and the build-identity check now run git with
  `GIT_OPTIONAL_LOCKS=0`, so a `git status` that refreshes stat data no longer rewrites `.git/index` under `index.lock`.
  A developer's `git checkout` could fail on that lock while a client polled `woods_status`.
  Git before 2.15 ignores the variable, so there the reads behave as before.
  `git diff` (the `woods:incremental` range) does not honour it and still refreshes the index.
- On a git older than 2.31, which cannot run the history walk, extraction no longer fails each walk and reports
  `history_read_failed` in the Rails log only. It skips the walks and prints one line on the terminal naming the
  version found and the version needed, once per process (a resident watcher says it once), and the
  `git_enrichment` summary records the reason `git_too_old`. A failing git walk now names git's first stderr line
  in its warning.
- `Woods::DependencyGraph#to_h` returns a snapshot that is the caller's alone. Edge hashes were already copies, but their `target` strings were the live graph's, and the nodes, reverse, file_map, type_index and stats sections were the memoised hash's own containers, so appending to a snapshot's edge target rewrote what `dependencies_of` answered and every later `to_h`. Every container and every string is now duplicated. No shipped caller mutated a snapshot, so published output is unchanged.
- `DependencyGraph#unregister` now drops the graph's memoized serialization, PageRank, suffix index and
  structural view, as `register`, `remove` and `annotate` already did; before, a caller that unregistered a unit
  read `to_h`, `pagerank` and `structural_graph` as they were before the call. Every mutator now clears memos
  through one private method, and a spec checks each mutator against a graph that never built them.
- Record whole constant paths in GraphQL dependency edges. A reference such as `Resolvers::Ledger::Create.new` or `Types::Inputs::DraftWidget` was recorded by a single segment (`Create`, `Types::Inputs`) and matched no unit. References are now read as written, resolved lexically against loaded constants (innermost nesting outward, then the top level), and kept as written when nothing resolves. A bare `WidgetType` inside `module Types` now yields a `type_reference` edge to `Types::WidgetType`. graphql-ruby built-ins (`GraphQL::Types::ISO8601DateTime`), core and gem classes, value constants, and references in comments no longer produce edges. Run a full extraction to replace the affected edges.
- The plugin edit hook queues refreshes again on jq 1.6 (Debian 12, Ubuntu 22.04). Its NUL check used
  `contains("\u0000")`, which jq 1.6 answers `true` for every string, so every root and path was rejected and no
  refresh was queued. The check now uses `index`, which answers correctly on jq 1.6 and 1.7.
- The session-start hook no longer reports "source freshness is unknown" for a current index when the machine is busy. Its deadline timer was stopped with TERM, and a timer still holding the hook's inherited traps ran the hook's cleanup, deleting the status it had just recorded. The refresh hook had the same race and could release its run lock early. Both now stop the timer with KILL, which runs no trap.
- Ignore multiline factory and model `subdomain:` attributes, transformed record hashes, and record-owned literal text when inferring test request hosts, while preserving encodings and nested executable URL/request options. Keep quoted, symbolic and empty literal options intact on Ruby 3.0. Direct `attributes_for` URL/request options respect plain-hash removal, selection and merge precedence for explicitly named symbolic fields; unresolved transformations retain possible literals without claiming a definite host. Copying converted keys into a plain hash preserves their uncertainty through later symbolic writes and removals. Reverse merges retain possible receiver keys when the fallback controls opaque key behavior; proven plain-hash selection, removal and same-key overwrites clear string and symbol hints independently, including grouped writes and nil removal through `compact`. Factory defaults, unnamed runtime options, variable values and arbitrary helper returns remain outside this heuristic. Refs #730.
- `woods-mcp-http` validates a configured `WOODS_MCP_HTTP_TOKEN` before it hydrates the index and reports an unusable token as the one-line `ConfigurationError` operator message (exit 2) instead of a backtrace after several seconds of hydration.
- The Index Server's background warm-up no longer stays `warming` forever when it dies of an exception outside `StandardError` and `ScriptError` (such as `NoMemoryError` or `SystemStackError`), or when its thread cannot be created (`ThreadError`). The warm-up now records `failed`, so waiting tool calls go on and `woods_status` reports `hydration` as `failed` with the error.
- Impact reports no longer raise `callback_side_effect_change` or `filter_chain_change` for moved lines alone (#1085).
  A callback operation's `line`, `statement_line` and `file` are left out of the comparison.
  So are a filter's declaration `line` and `file`.
  The risk evidence still shows them.
- Impact ranges are cheaper on large applications, with byte-identical reports. On a generated application of about 10,300 units with 753 changed, a range's comparison went from about 8.5 s to 4.6 s and from 6.2M to 4.1M allocations.
  - `RangeDiff` compares each unit's facets by value (`Woods::Impact::Value.same?`) instead of hashing the canonical JSON of every facet on both endpoints.
  - A unit whose file differs between the endpoints only in its `extracted_at` is parsed once and shared, frozen (`Woods::Impact::Endpoint::SharedParse`). `IndexReader#each_unit` takes an optional `decode:` for this; every result is still validated.
  - `Report.compare` takes `cache:`, a bounded `Woods::Impact::ReportCache` that keeps the comparison per resolved pair of payloads and parameters. `gen:N`, a SHA and `now` naming the same pair share it, and each report keeps its own selectors. A cached pair answers in about 40 ms.
- A saved impact report whose writer died part-way (a `SIGKILL`, an OOM kill, a container restart) no longer wedges its report ID. A report is now written into a private staging directory under `explorer/impacts/` and renamed into place whole, so a crash leaves nothing at the report's path, and the next save of that report removes the dead writer's staging directory. A report directory an older version left without its `impact.json` is recognized and replaced too, instead of being refused as a conflicting report on every later save; a directory holding anything a writer does not make is still kept and refused.
- `woods:impact`, `Woods::Impact::Report.compare` and `change_impact` now resolve a commit SHA that several retained generations recorded (incremental runs and the watch daemon extract again without a new commit). As `from` it names the commit's first capture, as `to` its last; only a prefix matching different commits is still ambiguous. Before, any SHA captured twice, including the current generation's own, could not be used at all.
- `woods:validate` and `graph_analysis` (`unresolvable_routes`) no longer report a routed action Rails serves by implicit render as `missing_action` (#726). A non-partial view template named for the action, in any format or handler (`show.html.erb`, `index.haml`), owned by the controller or by a controller it inherits from, resolves the route. A controller that defines `action_missing` (now recorded as `metadata.action_missing: true` and on its graph node) resolves every routed action. The graph cannot tell whether a controller renders implicitly at all, so a template beside an `ActionController::API` controller still resolves its action.
- Incremental extraction and `woods:refresh` refuse to build on a generation whose extraction-shaping configuration differs from this run's. A run that left out an initializer or loaded another environment used to publish a valid-looking generation without the facts that configuration produces (`reads_config` edges, `external_consumer` units, `exercises_route` edges). Each manifest now records `extraction_config`, one digest per setting in `Woods::Configuration::EXTRACTION_KEYS`; the refusal names the changed settings, never their values, and asks for a full `woods:extract`. A baseline written before this change warns and runs, and its next full extraction records the digests. The refusal is `Woods::ExtractionConfigChanged`, a `Woods::ExtractionError`. The watch daemon answers it with one full extraction in the same cycle instead of staying degraded until someone runs one by hand.
- An incremental run with `precompute_flows` now reassembles every controller whose published flow steps into a unit defined by a changed file, even when the dependency graph holds no edge from the controller to that unit (for example a lib class instantiated inside an action). Such a controller used to be carried forward with its old step lines, so its flow document drifted from what a full extraction writes (#945). The controllers come from the previous generation's flow inverse (`flows/by_unit.json`), or from its flow documents when an older generation has no inverse; an unreadable inverse or document stops the run rather than carrying a flow it cannot check.
- The incremental summary now names the blast radius beside the units written (`Re-extracted 450 affected units (blast radius: 7254 units).`), and the flow refresh line counts every published flow the run keeps (`N kept`) instead of only the re-extracted controllers it carried forward (#966). A bounded radius used to log 1 carried forward where the unbounded one logged hundreds, for identical output.
- Incremental extraction and targeted refresh no longer publish from a baseline they cannot read. When
  `generation.json` names a payload directory that is missing, or one that holds no `dependency_graph.json`, or
  names no payload while the output root holds no `dependency_graph.json`, the run refuses with
  `Woods::ExtractionError` before writing anything and names the directory. A graph held in memory by a reused
  extractor no longer stands in for a published generation's missing graph file, including a baseline that
  disappears while the run seeds it. Earlier writers started from an
  empty or stale graph and published a generation without the units and edges the run did not touch. Run a full
  `woods:extract` to rebuild the index; a full extraction now also recovers from an empty payload pointer, which
  it used to copy into itself until a filesystem call failed.
- An incremental run now re-extracts an unchanged unit whose reference resolves to a constant the run added,
  removed or redefined.
  Adding `Billing::ReconcileJob` used to leave an unchanged `Billing::Invoice` enqueueing the top-level
  `ReconcileJob` until the next full extraction, because the graph before the run held no edge to the new job.
  Jobs, services, mailers and model short names follow the same rule.
  A model that runs the reference through an included concern or a parent class is re-extracted with it.
  An edit inside a method body touches no constant and costs nothing extra.
- `woods:incremental` no longer refuses to run after an extracted edit is reverted. The default change set was only `git diff HEAD~1`, which describes the last commit and the working tree, not what the index holds: a reverted file left the diff while the index still carried the edit, and every later run failed with `Woods::SourceReferences::RebuildRequired` until a full extraction. A new file git did not track yet was ignored with exit 0, and deleting one that had been indexed left its unit behind. The default now also adds every file whose bytes no longer match the digest the published index records for it, and every recorded file that is no longer on disk, and prints how many it added. `CHANGED_FILES` and CI ranges are used as given.
- Incremental runs and targeted refreshes compare a re-extracted unit with the published one by what the extractor produced, leaving out the `dependents`, Git facts and source-reference edges the second pass adds. A unit with any dependent never matched before, so every Ruby change re-registered whole job and serializer families and published a generation. A Ruby change that alters no unit now ends as a no-op; a retained unit still has its dependents refreshed, and its Git facts rechecked when its own source changed.
- Three incremental triggers now cover the runtime facts their families
  publish, so an incremental run matches a full one. Adding or removing a
  job file under `app/jobs`, `app/workers` or `app/sidekiq` re-runs
  `scheduled_jobs`, whose `job_class_resolved` follows whether the named
  class is loaded. A model file under a pack or engine
  (`packs/billing/app/models/invoice.rb`) re-runs `database_tables` and its
  consumers, as a model under `app/models` does, so table ownership follows
  it. A root-level `node_modules/` directory is excluded from
  `config.graphql_document_paths` like a nested one; `**/*.graphql` no longer
  indexes installed packages' operation documents.
- When the index directory does not exist, `woods-mcp` and `woods-mcp-start` now say that the process sees
  nothing at that path, and that a server run inside a container needs the container path (for example
  `/app/tmp/woods`) while a server on the host needs the host path, before the extract advice.
- Library classes now carry their `:inheritance` edge (#965). A library is usually still a pending autoload during extraction, so the runtime lookup the edge relied on found nothing and no library unit got one. The parent is now read from the class's own declaration and resolved lexically against what the runtime defines or registers, without loading either class. A parent that overrides `self.name` no longer produces a dangling edge: the edge names its constant, for every unit type, controllers and mailers included. A library declared as `module A` then `class B::C` is now a reference target (#956). On a production app, 105 library units had a published parent and no edge, and 99 PORO edges pointed at no unit; `:structural` incremental runs and `dependents` answers could not reach those children.
- Controller actions defined outside the controller class are now indexed: a routed action from an included concern, from a module prepended out of another controller's file, or from a base controller appears in `metadata[:actions]` and gets a request flow assembled from its defining body, with the controller's own before filters. Each action's owner, defining unit, file and line are recorded in `metadata[:action_sources]`, and a `:action_source` dependency edge to the defining unit makes an edit to that file re-extract the receiving controllers and rebuild their flows incrementally. Each controller also gains an `:inheritance` edge to an app-defined parent controller, so a routed action a base controller gains later reaches its subclasses; editing `ApplicationController` now re-extracts every controller and rebuilds their flows. **Behavior change:** an action is now admitted only when its method body is application source and its name is not a setter, so public methods a gem DSL defines on a controller (for example `expose(:widget)` readers and writers) are no longer actions and no longer get flows. A method counts as an action without a route only when the controller defines it in its own file; public helpers from mixins, base controllers, or an app DSL defining methods from another file count only when routed.
- Update the CI-only MCP Inspector pin to 2.12.0 and refresh its Vite lock
  resolution within Inspector's declared range. This resolves the currently
  reported TypeScript SDK and Vite audit findings. The Inspector and its Node
  dependencies are development tooling and are not shipped in the Ruby gem.
- Refresh the CI-only MCP Inspector lock resolution of `undici` (8.12.3) and `fast-uri` (3.1.9) within their declared ranges, resolving the newly reported audit findings. These Node dependencies are development tooling and are not shipped in the Ruby gem.
- `rails generate woods:install` writes `config/initializers/woods.rb` and nothing else, and needs railties only: the generator no longer loads Active Record at file load, so it runs in an application without it (#618). The legacy `woods_units`/`woods_edges`/`woods_embeddings` migration, which Woods 2's shipped paths never use, is written only with the new `--legacy-migration` option; without Active Record that option is refused before anything is written. The generated initializer no longer claims that installing the `tokenizers` gem gives exact token counts; counts are estimates unless a model-matched tokenizer is injected. The generator is now exercised for real in the suite (default, repeat, pretend and refusal runs on a railties-only bundle; the legacy migration under the Rails appraisal rows).
- Stop turning an interpolated partial name (`render "rows/#{kind}"`,
  `json.partial! "receipts/_#{order.kind}"`) into a render edge to a template
  that cannot exist. ERB, HAML, and jbuilder templates list it in
  `unresolved_partials` with kind `interpolation`, and drop it from
  `partials_rendered`.
- A test that sets an IP request host (`host! "127.0.0.1:3000"`) is read as a host without a subdomain, as Rails reads it. The host was split on its dots like a domain name, giving the subdomain `127.0`, which satisfied a wildcard subdomain constraint and could link the test to a subdomain-only route.
- The Ollama and Qdrant clients and the MCP provider probe connect to a bracketed IPv6 literal host (`http://[::1]:11434`, `http://[fd00::5]:6333`) by its address. The brackets were handed to the socket layer as part of the hostname, so such a URL failed with a name-resolution error even though the Qdrant private-host check already read it correctly.
- A small domain cluster with no edges to any other cluster no longer stops small-cluster merging. Other under-size clusters still merge into their most-connected neighbor, and the isolated one is left as it is.
- A jbuilder `json.array!` or other `json.*` call whose arguments start on the line after an open parenthesis now keeps its `partial:` edge. Statements continue while a parenthesis is open, as well as after a trailing comma.
- A class with job ancestry (`ActiveJob::Base`, `Sidekiq::Job`, or
  `Sidekiq::Worker`) defined in an application file is exactly one unit, a
  `job`, even when it is the primary class of an `app/models` file.
  PoroExtractor defers to the shared `Woods::Extractors::JobAncestry`
  predicate instead of emitting a duplicate `poro` unit, and the job unit
  keeps its job metadata, `job_enqueue` edges, and resolved source
  references.
- Any unit whose source enqueues a job (`perform_later`, `perform_async`, `perform_in`, `perform_at`, or `.set(...)` before one) now records a `:job_enqueue` edge to that job, resolved through the lexical nesting at the call site, beside its existing `:code_reference` edge. Only job units recorded `:job_enqueue` before, so an enqueue written in a model or controller was indistinguishable from a plain mention of the job. `consolidate_dependencies` keeps a `:job_enqueue` edge beside the first edge to the same job.
- A job whose queue comes from a block (`queue_as { ... }`) no longer publishes the block's
  `#<Proc:0x... path:line>` text as its `queue` metadata.
  That text held a process address and a host file path, so two full extractions of the same app differed.
  The class-discovery path now applies the rule generated jobs already follow:
  a queue stated as a string or symbol is kept by name, and a computed one is left out.
- Job units now take part in the source-reference pass as callers, so a
  job gains the same resolved `code_reference` edges to application classes
  that a model, service, or PORO with the same source would have.
- A comment or string that mentions `retry_on`, `discard_on` or a job callback no longer becomes job metadata. `NotifySubscribersJob`, whose comment says it "declares no retry_on or discard_on", published `retry_on: ["or"]`; job declarations and `callbacks` are now read from calls (or from the loaded class), never from text.
- Job extraction admits classes by runtime ancestry as well as by source
  markers: any class defined in the application whose ancestors include
  `ActiveJob::Base`, `Sidekiq::Job`, or `Sidekiq::Worker`. Marker-less worker
  leaves and iterable jobs without `def perform` become `job` units, so
  `perform_async` call sites now resolve to them. Gem-defined jobs stay out.
  Class-discovered jobs resolve their file under every job directory, and job
  units record `metadata[:parent_class]`.
- `create_join_table` is read with the table name Rails gives it. `create_join_table :catalog_categories, :catalog_products` was recorded as `catalog_categories_catalog_products`; Rails writes the prefix the two tables share once, `catalog_categories_products`. A `table_name:` option now overrides the derived name, so the migration's `tables_affected` and its `:migrates` edge point at the table that exists instead of listing it as unresolved.
- Compact `lookup` ranks a unit's own matching methods ahead of the concerns inlined into it.
  A concern block holds a whole module and so matched more query terms than any one method;
  a few concerns could take the budget while the unit's matching action was omitted.
- `lookup` says what to do when `budget` or `query` is passed without compact or outline evidence,
  and the schema states that a full lookup refuses them.
- A rake task unit's source names the line of the file that defines the task.
  The unit still carries the whole rake file, because a task calls the helpers its file defines.
- `woods-extract` binds its capture to the physical application root (`File.realpath`) and the booted child compares its own root the same way, so a symlink alias passed to `--root` now verifies the boot boundary instead of silently publishing `boot_verified: false`; incremental paths named through the alias still resolve. A handed-off capture the child cannot consume is now reported once on stderr by the binding that failed (root, output, operation, rules, parent process, nonce, snapshot), never by value.
- `woods-extract incremental` keeps a symlinked source under its in-tree path instead of resolving it to the symlink target, so the source is dispatched like any other instead of being dropped or refused. A path named through an alias of the root still resolves under the physical root.
- Lexical retrieval no longer keeps every new word a query contains.
  The index stemmed query terms through the same memo it fills while tokenizing the corpus, so each term no unit holds
  stayed in memory until the next generation was built, outside the token cache's budget.
  A long-lived lexical server grew by up to about 145 KB per maximum-size query of new words.
  The memo is now frozen once the index is built; query terms are stemmed without being kept, and matching is unchanged.
- Job enqueue, service and mailer references now resolve through the lexical nesting at their call site, the way Ruby's constant lookup does: each enclosing class or module innermost first, then the innermost one's ancestors, then the top level. `PingJob.perform_in(...)` inside `class Shipment` used to record a `PingJob` edge that matched no unit when the job is `Shipment::PingJob`; it now targets `Shipment::PingJob`. A reference keeps its written name outside any class or module, after an explicit `::`, or when no candidate is a loaded constant. A job that enqueues itself by its bare name inside its namespace no longer gains a dangling self-edge.
- An explicit `reload` in lexical mode no longer keeps the corpus it replaced.
  The served retriever took only the new snapshot and kept the index, retriever and decoded units it had built itself,
  so it held two corpora until the next generation was built.
  A reload now installs the new build's whole state, and the next generation reuses the installed corpus.
- Lexical `codebase_retrieve` ranks the unit that answers more of a question above units that repeat one rare word: terms are singularized (a question about "labels" reaches `set_label`), and a document's score is weighted by the share of the query's words it holds. In full evidence, one long top source no longer takes the whole budget and ends assembly: each source gets a fair share among the next four candidates, so a lexical answer keeps several sources.
- Lexical document and snapshot reuse across generations is now tied to the lexical configuration key: after a change to the stemmer rules, stop words or tokenizer, a hard-linked unit is re-tokenized rather than served from the previous generation's tokens. After an explicit reload installs another snapshot, a generation that republishes the units of the last build is served that build's own snapshot, not the installed one.
- Lexical retrieval's faster tokenizer again yields exactly the terms of the former whole-text splitting for text whose lower-case form is not all letters and digits. "İ" (U+0130) lower-cases to "i" and a combining dot, which ends a term, so "İstanbulRoute" is the terms "i", "stanbul" and "route" again rather than one term holding the dot. A spec checks the tokenizer term-for-term against the former definition.
- A library module that a model includes is counted once by the manifest and the dependency graph, as a concern and not as a second library unit. A booted example now covers a full run and the removal of the include.
- A module under `lib/` that a live model includes or extends is now published as one `concern` unit, not also as a `lib` unit under the same identifier. The concern wins, as it already does over the PORO sweep for modules under `app/models`. Incremental runs and `woods:refresh` move the unit between the two families as an include is added or dropped, so `woods:stats` and the dependency graph agree.
- The native (`listen`) file watcher no longer starts after it has been stopped. A stop that arrived before or during startup used to leave a running listener with nothing left to stop it, and a stop that made `listen` refuse to start was reported as a failed backend, which sent the daemon to its polling fallback.
- A locked writer (`woods:extract`, `woods:incremental`, `woods:refresh`, the gem map and the MCP `pipeline_extract`
  run) no longer waits up to a second after its work ends. The lock heartbeat now wakes as soon as the block finishes
  instead of sleeping out its current one-second tick; beat timing is unchanged.
- A compact or outline `lookup` no longer sends every selected span twice.
  The evidence text already names each span's kind, lexical owner, name and published lines, so the records in
  `structuredContent.data.evidence.spans` now carry only `name`, `start_byte` and `end_byte`, plus `receiver` and
  `physical_location` when present.
  A 41-method outline drops from 15,928 to 8,851 characters sent.
  Unit-level provenance and `codebase_retrieve` evidence records are unchanged.
- `lookup` of `Owner#method` / `Owner.method` now answers the definition Ruby calls, read through the owner's
  published superclass chain, and says so where the index cannot tell. A unit that inherits a superclass's
  override of an inlined concern's method answered the concern's method; the parent's own definition is now the
  answer, named in `inherited_from` (`member_of` stays the asked owner). Several inlined concerns defining one name
  answered the later line, which for a model is the concern Ruby reaches last; a model's concerns are now ranked in
  their published `included_modules` order, while a controller's, sorted by name, are listed as `candidates` with
  a statement that Woods cannot tell which one Ruby calls. A concern a class prepends now outranks its own body,
  and a `prepend` of a module whose source is not inlined adds a `caveats` entry, as does an inlined-concern answer
  under an unpublished parent (an abstract `ApplicationRecord`) when no read unit's body is shown, by a Prism
  walk, to include that concern, since the parent's own definition could then come first. A concern unit no
  longer answers `Concern.x` for a definition in its own `class_methods do` block; the not-found answer says it
  is a class method the concern gives to its includers. The `statement` now says how the answer was established
  (own body, inherited, inlined, prepended).
  A class nested in its own superclass's body, published as its own lexical range (a nested job or PORO), answered
  the enclosing class's definition of the name; it now answers its own, and inherits only what it does not define.
  A name a class body defines by a call rather than a `def` (`attr_reader`, `alias_method`, `delegate`,
  `define_method`, ...) answered a superclass's `def` as inherited; that level's call is now the answer, under
  `defined_by`. A call Woods does not know that carries the name (a base class's DSL) now gives an answer that
  says Woods cannot tell which definition Ruby calls and lists `candidates`, the call first and then every
  definition past it, instead of presenting the superclass's. Such a call with no other definition of the name on
  that side leaves the member `not_found`, as before, and the message names the call.
  An answer from such a call states the visibility Ruby gives it where Ruby fixes it (`delegate` public unless
  `private: true`, an alias that of the method it copies), and no longer reads "a instance method" without one.
  Common Rails calls are read by the side they define: associations, `attribute`, `alias_attribute` and
  `store_accessor` define instance methods, ranked where Ruby ranks the modules they define into; `scope` a class
  method; `class_attribute` both sides, as its options allow; and `serialize`, `has_secure_token`, `layout`,
  `helper` and `rescue_from` define none of the names they carry.
  A `delegate` or `alias_method` passed to `private` (`private delegate :x, to: :y`) is answered as private, as
  Ruby makes it, not as public or as the aliased method's visibility.
  An answer from `scope` now states its visibility (public, unless a later `private_class_method` names it), as the
  other Rails calls' answers do, in the owner's own body and in a superclass.
  A Rails call names only the methods it defines: an association, `attribute` or `alias_attribute` its first
  argument (not `attribute`'s type), and `store_accessor` each key under its `prefix:` and `suffix:`.
  `accepts_nested_attributes_for :items` after `has_many :items` no longer turns `Owner#items` into a cannot-tell
  answer: it defines `items_attributes=` only. `composed_of` and `enum` (its value scopes and `value?`/`value!`)
  are read as definers, and `delegate_missing_to`, `attr_readonly`, `normalizes`, `encrypts`, `default_scope`,
  `queue_as`, `retry_on` and `discard_on` as calls that define none of the names they carry.
  A `store_accessor` or `enum` option that is not a literal no longer hides the names the call may define: a
  superclass method such as `lamp_glow` under `prefix: SOME_CONSTANT` is a cannot-tell answer, not a confident one.
  A candidates answer no longer says "the definition above overrides" a farther definition.
  A `delegate` whose prefix is not a literal no longer leaves a superclass's prefixed method as the confident
  answer, and a plain-text lookup again says a method's file line is not mapped where it is not.
  A parent named with a type by its `:inheritance` edge is no longer read from another type's unit published under
  the same identifier: the chain stops there and says so, naming both types.
- `Woods::MCP::LookupPages.merge_json_units` no longer changes the pages it merges.
  It assigned the first page's nested objects into the result and merged later pages into them.
- A `lookup` page is now at most its page limit, measured on the whole text sent.
  JSON pages were sized by each part's own text, without the indentation they are printed at or the
  escapes of a cut string, and text pages did not count their position lines, so a page could run well
  past the limit.
  Every part is now measured as it is printed beside the page's `lookup_page` object at its longest, and
  a long string is cut by its escaped length.
  A `max_chars` below 1,000 is refused by the tool's input schema.
  A server limit below 1,000, or (in JSON) a page size at which a single list item does not fit, is
  refused with `invalid_params` and `_meta.required_max_chars`: the smallest page size that serves this
  unit in this format, so one retry at it succeeds.
  Pages are cut differently than before, so an `answer_id` from an earlier version is refused as stale.
- `lookup` refuses a `type` it cannot resolve with `invalid_params` and lists `accepted_types`, matching `search`, instead of answering `not_found` with a hint to search that sent agents in a circle; an untyped `lookup` of an identifier published under more than one type now names every type in `_meta.ambiguous_types`.
- Mailer and ViewComponent `_path`/`_url` references no longer record a `via: :url_helper` edge to a route name that matches no unit. A helper naming a live route already targets the controller that route dispatches to (`via: :link_to`); a name with no live route now records no edge. The shared navigation scan also stops reading a keyword label (`base_url: host`) or a method the source defines (`def tracking_url`) as a route helper. A shorthand keyword with no value (`t('.notice', widgets_path:)`) passes the helper's result, so it still counts as a call.
- The advice for an unreadable `generation.json` no longer says to restore it to the newest retained `payloads/gen-<n>`.
  A writer moves its stage into place before it writes the marker, so a retained directory may never have published.
  Once the marker's number has gone backward, a writer can also replace a directory an older marker names.
  The writer refusal and the watcher now share one message.
  Restore the marker only from a complete backup of the marker and the payload directory it names.
  Otherwise keep the old output directory as it is, and extract and validate into a fresh one.
  `docs/TROUBLESHOOTING.md` gives the marker's shape and the reason.
- `woods-mcp-start` now hands over to `woods-mcp` under the Ruby that ran it (`RbConfig.ruby`, so a Ruby installed under a path with spaces also works) instead of through the `woods-mcp` shebang, which could pick another Ruby off `PATH` and fail with `cannot load such file -- active_support/inflector`. A launcher started from a source checkout with `ruby -I <checkout>/lib exe/woods-mcp-start …` now carries that `lib` forward through `RUBYLIB`, ahead of any other entries (including another checkout's `lib`), so the server no longer activates an installed Woods gem and fails with `Gem::ConflictError`. Launches through `bundle exec` and the packaged binstub were not affected.
- MCP tool text in the Markdown, Claude and plain formats no longer prints Ruby `inspect` output.
  A nested value in `lookup` metadata, a tool result with no renderer of its own, graph analysis stats
  and a search's applied scope read `(key: value)` and `[a, b]` (`null` for a missing value inside them),
  not `{"verb" => "GET"}` or `["a", "b"]`.
  A whole-unit `lookup` lists each dependency and dependent as `key: value` pairs, not a Ruby Hash.
  The plain format now separates them with `; `.
  It prints no key for a value that says nothing (nil, `""`, `[]`, `{}`, or a list or object of only
  those), at the top of its metadata or nested inside it, and no metadata heading when nothing is left.
  `false` and `0` are still printed.
- The self-map's method units now come from the method table, so they include the wrapped and conditional
  definitions it reads.
  `private def`, `protected def`, `private_class_method def self.x` and `memoize def` were missing.
  So were the singleton copies of `module_function` methods (808 in Woods' own source).
  A `def` inside parentheses (`flag ? (def a = 1) : (def a = 2)`) and methods defined by metaprogramming are
  still not read.
  Visibility now follows Ruby: `private :name` after the definition, `initialize` and `respond_to_missing?` are
  private, and a `module_function`'s instance side is private.
  A method call graph keeps calls on absolute constants (`::Parser::CurrentRuby.parse`), which it dropped.
- `metadata.methods` lists definitions the method table skipped: those passed to any call (`memoize def total`,
  `private memoize def total`),
  in a `begin` body, under `if`, `unless`, `elsif`, `else` or a modifier, and in a block of the body.
  An entry for a definition Ruby runs only on one path carries `candidate: "conditional"` or `candidate: "block"`.
  Entries the table already held keep their keys and values,
  unless a newly read later definition of the same name replaces one, as Ruby does.
- The self-map publishes each alternative body of one method in one file (an `if`, `elsif` and `else` each
  defining it) as its own unit, `Alt#pick [lib/alt.rb, occurrence 2]`, instead of writing them to one artifact
  and listing the shared identifier twice, which the index reader refused.
  The self-map writer now refuses two units that would share an artifact.
- A member `lookup` no longer answers one of several definitions of a method that the source does not order,
  such as the bodies of an `if` and its `else` or the branches of a `case`, as the method Ruby calls.
  It lists them under `candidates` with a statement that Woods cannot tell which one Ruby calls,
  unless a controller's `action_sources` names the one Ruby installed.
  The method table now also reads definitions in the branches of a `case` as `candidate: "conditional"`.
  Where Ruby may run none of those definitions and their body holds no plain `def` to fall back to, the next
  definition (the superclass's, or a plain `def` behind a call Woods does not know) is named in a caveat as the
  one Ruby then calls, not listed as overridden.
  An earlier plain `def` that an `if` and its `else` both replace is listed as overridden, not as a candidate.
- Action chunks now publish the method body Ruby dispatches: the per-file method map is keyed by `[name, line]` and selected through `source_location`, so a redefined action, two classes in one file sharing an action name, or a `class << self` def beside the instance method no longer publish the first `def` by that name. Flow documents index class methods (`def self.x`) and no longer fall back to the whole unit when the called method is not defined locally, which reported unrelated operations as the method's. An enqueue nested in another call's arguments (`Audit.record(NotifyJob.perform_later(...))`) now yields its `async` operation.
- `metadata.methods` now publishes the kind and visibility Ruby reports for each definition.
  `initialize`, `initialize_copy`, `initialize_dup`, `initialize_clone` and `respond_to_missing?` are private
  instance methods even under a bare `public`.
  `module_function :name` after the definition makes the named methods `module_function` entries, as the bare and
  inline forms already did.
  `private_class_method def self.x` records the method (it was missing), `public_class_method` is honored, and a
  later `public :name` or `protected :name` on a module function splits it into an `instance` and a `singleton`
  entry.
  A `def` written inline after `private`, `protected`, `public`, `private_class_method` or `public_class_method` under
  a bare `module_function` is now read as a module function, then changed by that call.
  `private_class_method def x` there was an `instance` entry reading public and is now private on both sides, and
  `private def x` keeps its public singleton copy.
  Such an inline `def` passes its name to the call as Ruby does, so `private_class_method def a` beside an earlier
  `def self.a` now marks `self.a` private instead of the new instance method, and `private def self.b` marks an
  instance method `b`.
  A `def self.x` inside `class << self` is left out instead of replacing the owner's own `self.x`: Ruby defines it
  on the singleton class's singleton class.
  The same holds for a `def` in a `class << self` nested in another `class << self` or in a `class_methods do` block.
  A `def self.x` under a bare `module_function` is a `singleton` entry, not a `module_function` one: Ruby defines
  no instance method for it.
  The table now applies the body's statements in order: a later definition replaces the earlier one on the same
  side, and `module_function :a` replaces an earlier `def self.a`, so no superseded definition is left beside the
  live one for a member lookup to choose.
  A spec evaluates each covered form and compares the table, visibility and definition line, with Ruby's own answer.
  A `def self.x` inside `class_methods do` is left out too: it defines a method of the ClassMethods module, which an
  includer never receives, and its entry sat beside the sibling `def x` as a second `singleton` entry.
- Middleware arguments that are procs, and methods of anonymous middleware classes, are now labelled by a stable site (`woods-1.0.0/lib/woods/railtie.rb:12`, `config/application.rb:20`) instead of an absolute path (#968). The middleware unit no longer differs between machines or containers that install the same gems in different places, as callback and filter labels already did.
- Concern `include`/`extend` edges and `metadata.included_modules`, and the `*Helper` includes of Phlex,
  ViewComponent and mailer units, now come from real `include`/`extend` calls with constant arguments in the
  Prism tree.
  A comment such as "the include of this module" no longer produces a concern dependency named `of`, and a
  string, heredoc, method name or `extend self` declares nothing.
  Every constant of `include A, B` and of a multi-line argument list is now read, not only the first.
  A concern's `metadata.included_modules` no longer lists a module the concern declares in its own body, such as
  the `ClassMethods` a `self.included` hook extends the including class with, whether written `ClassMethods`,
  `self::ClassMethods` or in full.
  A module the concern brings in from elsewhere stays listed wherever the call is written.
  The `*Helper` includes of Phlex, ViewComponent and mailer units count only calls without a receiver or on
  `self`, outside a method body.
  A constant's name comes from its parsed path, so a comment inside a multi-line `Depot::` + `Weighable` path no
  longer ends up in the name.
  A qualified declaration such as `module Outer::Trackable` inside `module Outer` is read as `Outer::Trackable`, so
  its own `ClassMethods` stays out of `metadata.included_modules`.
  `extend self::ClassMethods` in a concern's body or `def self.included` no longer records an `extend` edge to a
  concern named `self`, and `include self::Helpers` there targets the concern's own `Helpers`.
  Where `self` is the including class or cannot be told (`base.class_eval { }`, `included do`, any other block,
  an instance method), a `self::` constant gives no edge and is not listed in `metadata.included_modules`.
  A module found at runtime and written inside its namespace (`module Depot` around `module Trackable`) resolves
  `self::` and its own nested modules against its full name, `Depot::Trackable`.
  A source that already declares that full name is read as written, so a `Depot::Depot` concern's own
  `ClassMethods` gives no edge.
- A constant written straight in `include`, `extend` or `prepend` now publishes an `include` or `extend` dependency edge instead of a `code_reference` one, for every unit type the source-reference pass covers (#959). Models, controllers and concerns already emitted these edges for their runtime mixins; mailers, jobs, services, POROs, lib units and the other class-based types did not, so `incremental_blast_radius_depth = :structural` stopped one hop short of, for example, a subclass mailer whose base mailer includes a changed concern. An identical edge an extractor already records is not added twice. The source reference cache moves to format 9, so the first incremental run on an older index asks for one full `woods:extract`.
- Model callbacks declared with `on:` now publish it as `conditions.on` (`after_commit :notify, on: :create` gives `["create"]`). The scope was lost: Rails encodes it as a generated lambda, which appeared as an opaque `"Proc"` under `conditions.if`. It is read from the lambda's captured local (`fire_on` for commit callbacks, `options[:on]` for validation callbacks) without calling it, and the generated lambda is no longer listed under `if`. Re-extract to refresh model units.
- An incremental run that re-runs the table units also re-extracts a loaded
  model whose table was created, dropped or re-qualified by that change, so
  its `table` edge, columns and schema header match a full extraction without
  re-running every model.
- Extract three module shapes that produced no unit (#673). An `ActiveSupport::Concern` that no model includes becomes a `poro` module unit when it has a `ClassMethods` method or an `included` / `prepended` block, with `active_support_concern: true` and the `ClassMethods` names in `class_methods`. A singleton method wrapped by a prepended memoizer, or redefined in place by a helper in another file, still counts when the module body declares it with `def`. A constant-only module becomes a unit with its constants in `metadata[:constants]`. A namespace file whose governed constant is a module now also emits the classes nested in it that define a method. Namespace-only modules remain excluded.
- Validator-to-validator edges keep the referenced validator's full
  constant path (`Cart::ShippableValidator`) instead of only its last
  segment, so they resolve to the namespaced validator unit.
- A constant read through a unit's class credits the unit (LOS-126). `Kit::Button::VARIANTS`, `::CoreModel::UNSHIPPED` and `Library::Book::STATES` now resolve to `Kit::Button`, `CoreModel` and `Library::Book` in the constant-reference pass: the path is cut back while it names a value, the first class or module reached is the target, its `metadata.references` span covers the class path as written and carries no `method`. A class or module nested in a unit (`Kit::Button::Icon`) is its own constant and credits nothing but itself, so the regex model scan no longer links a model for `Library::Book::Chapter.new` when `Chapter` is a loaded class or module; a value or an unloaded name read through the model still does.
- A flow now lists an enqueue anywhere in an expression a call evaluates as an async operation.
  Keyword arguments, arrays, hashes, parentheses, splats, ternaries, `||` and interpolation all count.
  An enqueue in a receiver chain counts too, as in `render json: { id: ReportJob.perform_later.job_id }`.
  Before, only an enqueue passed directly as a positional argument, or nested in another call there, was listed.
  An enqueue inside a lambda or proc argument, or a `defined?` operand, is still not listed: it does not run there.
  Run a full extraction to refresh precomputed flows and callback `operations`.
- A job class nested inside another class's file no longer inherits the enclosing class's edges. Its source, enqueue edges and data dependencies now come only from the lines of its own class body, so it no longer shows a job enqueuing itself or a data dependency written in the enclosing class's methods. The enclosing class keeps its own edges.
- The `notion_sync` MCP tool no longer reports `synced: true` for a run that hit errors. The result now carries a `completeness` hash in the same shape as `search`: `status` (`complete`, `partial` or the new `failed`, which search never emits), `reason` (`exhausted`, `page_errors` or `nothing_synced`), `has_more` and `total_errors`, the error total before the listed `errors` are capped at ten. A non-complete run also sets `partial: true` and a `hint`. `synced` is false only when nothing synced. `Woods::Notion::Exporter#sync_all` also returns `error_count`.
- Target the class an association resolves to. `has_many :links, class_name: "PlanLink"` on `Pricing::Model` recorded `PlanLink`, though Rails resolves it to `Pricing::PlanLink`. Edges and association metadata now use the reflection's own class, then a lexical lookup from the owner's namespace, then the written name. Run a full extraction to replace the affected edges.
- `script/parallel-rspec` with `COVERAGE` set now clears the coverage directory it reports into, not always `coverage/` under the checkout, and fails when a process's result is missing from the merge instead of reporting a partial total.
- A targeted refresh or an incremental run no longer leaves the index reading as `drifted` right after it adds a file
  (#1124). `refresh` also re-runs every whole-app family whose rule matches a file of a named family that the
  family has not recorded yet, so `refresh(:rake_tasks)` after a new rake file re-runs `test_mappings` and
  `refresh(:factories)` after a new factory file re-runs `test_support`. When an
  incremental run skips the table family because no schema input changed and table ownership is unchanged, it
  records the new model-directory file in `whole:database_tables` without re-running the family. A later edit to
  the file still reads as changed.
- The `path` tool's evidence no longer depends on hop order. A path whose weakest class is `static` read
  `at least static` whenever its first `static` hop came from a label two mechanisms share, even when a later
  hop was exactly `static`; it now reads `static` and names that exact hop as `weakest_hop`. A path is
  `at least` its class only when every hop of that class is.
- A pattern-only Index Server boot (no embedding provider, no `woods.json`) now ends in a terminal `not_configured` bootstrap state with a reason in `woods_status`, instead of reporting `hydrating` forever; `WOODS_REQUIRE_INDEX=1` now also refuses a static source map, which previously bypassed the check.
- A library class under a namespace nothing has loaded yet (a compact `module A::B` declaration in an autoloaded `lib/`, where Zeitwerk registers `A` as a pending autoload) is now a reference target. The constant lookup used to drop the pending-autoload evidence at the unloaded segment, so every reference to such a class was discarded: no source-reference span and no `code_reference` edge, and the class was missing from its callers' dependents and blast radius. On one field app that was 56% of lib units (#956). The library is matched only when it is a `lib` unit whose static declaration names it and whose file is where the namespace's absolute autoload path puts it (Zeitwerk's file-to-constant convention); a relative path, another file, another unit type or an identifier published twice still stays unresolved.
- A pending library class whose parent is named relatively (`class Child < Base` inside `module Outer; module Scope`) now gets its inheritance edge to the class Ruby binds. When `Outer::Scope` included a module that also defines `Base`, the edge pointed at that module's `Base` instead of `Outer::Base`, so the structural blast radius followed the wrong parent and missed the real parent's descendants. Each enclosing scope's own constants are now checked first, innermost out, then the innermost scope's ancestors, then the top level, matching Ruby's lookup order. Nothing is loaded and no autoload or `const_missing` runs.
- The packaged MCP server can serve a pgvector index on Active Record 8.0 and 8.1 again.
  It opened its `WOODS_PG_URL` connection with `ConnectionPool#connection`, which Active Record 8.0 removed.
  Boot then failed with a `NoMethodError` backtrace.
  It now calls `lease_connection` where the pool has it (7.2 and later) and `connection` before 7.2.
  That also ends the 7.2 deprecation warning.
  A failure to open that connection, a missing `activerecord` or `pg` gem included, is now one `BootstrapError` line.
  The URL and its password are left out of that line.
  A pgvector store that cannot be opened at boot, such as a database that refuses the connection, gives the same.
  Both exit with status 2 instead of a backtrace.
- A pipeline cooldown entry whose timestamp cannot be parsed no longer disables the 5-minute cooldown. `PipelineGuard#allow?` now refuses that operation as corrupt state, the same way it refuses an unparseable state file, and `PipelineGuard#state_status` takes an optional operation and reports `:corrupt` for it; other operations are still judged by their own entries.
- A `pipeline_extract` or `pipeline_embed` call whose start failed after its task record was written (for example, the cooldown record could not be saved) now marks that task `failed`. Before, the record stayed `working` for as long as the server process lived, so a client polling it never got an answer.
- Validator extraction admits every class a file under `app/validators/` is
  named for, so plain validator objects (an arg-less `validate`, `valid?`, or
  delegated `errors`) become `validator` units with
  `metadata[:validator_type] = :plain`. ActiveModel validators are unchanged.
  Models that construct these validators now gain `validator` edges.
- Require an application-defined constant for a polymorphic interface edge. `belongs_to :addressable, polymorphic: true` recorded a `polymorphic_interface` edge when a gem defined a constant named `Addressable`. The edge now needs a class or module the application itself defines; a gem-owned name produces no edge. The interface name stays in `metadata[:polymorphic_interfaces]`.
- A model whose polymorphic `belongs_to` declares `inverse_of` (including the association `delegated_type` defines) is extracted again. Reading the association asked Active Record to compute the inverse, which it cannot do for a polymorphic association, and the error dropped the whole model with only a warning while the run reported success. The association now publishes the declared `inverse_of` name. An association that raises any error while its metadata entry is built is now skipped with a warning, where before only a `NameError` was; that rescue covers the association metadata, not every pass that reads associations.
- Decide PORO and job ownership by one rule (#672). The PORO sweep, owner fallback, nested classes, and incremental family pruning now ask `ClassFamilies`, whose job family is `JobAncestry.admitted?`, the rule `JobExtractor` admits by. A class with job ancestry that the job family refuses, such as one generated with `Class.new` in a file that does not declare it, is no longer withheld from both.
- Host source is now read as UTF-8 whatever the process encoding. A bare `File.read` tags bytes with `Encoding.default_external`. A Rails boot sets that from `config.encoding` (UTF-8 by default), so a booted extraction under `LC_ALL=C` already read source correctly. Code that reads without that boot, or a host whose `config.encoding` is not UTF-8, got US-ASCII or that encoding instead, and the first regex or Prism call on a multibyte byte raised, so the extractor skipped the file. Every extractor and the incremental re-add of a moved class now read host source as UTF-8, almost all through `Woods::SourceFile.read`. A Solid Queue `recurring.yml` with multibyte YAML is read the same way.
- A source file holding bytes that are not valid UTF-8 now keeps its unit on every host, UTF-8 included. The bytes are replaced with U+FFFD; before, the first scan raised and the unit was dropped. Readers that refuse or report invalid UTF-8 by design keep doing so: the `lib/` extractor, route files and the test support catalog refuse it, config file outlines report it as a parse error, and an external consumer declaration file with invalid UTF-8 is a configuration error.
- Keep promoted concern metadata and dependencies within their owning declarations, and preserve class-method names from `class_methods do` and `module ClassMethods`.
- `Woods::PublishedIndex#unit(identifier, type:)` and `#units` now read unit bodies through the MCP reader's guarded typed path instead of a duplicate: a symlinked type directory or unit file, a unit body naming another identifier, or an indexed identifier whose unit file is missing, raises `IOError` instead of being served to (or silently dropped from) RuboCop cops and gate scripts. The `graphql`/`rails_source` family aliases keep their PublishedIndex meaning, and a `generation.json` that parses but names no valid generation now raises `CorruptPointerError`.
- When the Puma launcher stops unexpectedly, Puma's log now says that maintenance is inactive until Puma restarts,
  and that restarting Puma resumes it.
  It no longer tells the developer to fix the launcher configuration, which sent them looking for a fault that was
  usually not there (a killed launcher prints the same message); it points at any error the launcher printed instead.
- A Pundit policy's nested `Scope` class now ends at its own `end`. The scanner counted only `class`, `module` and `do` as block openers, so the `end` of a multi-line `def resolve` closed the Scope early: predicate methods later in the Scope were listed as the policy's `authorization_actions`, and a `private` inside the Scope hid the policy's own actions declared after it. The Scope's extent now comes from the parsed source, and source that does not parse falls back to a line scan that counts every block opener and ignores keywords in comments and strings.
- A rake task body now keeps a statement that shares a line with the block's `do`/`{` or `end`/`}` (`task backfill: :environment do ::Tenant.where(active: true).find_each(&:touch)` followed by `end`). The body used to be only the lines strictly between the two delimiters, so such a statement reached no dependency scan and the task carried no edge to the model, service or job it named; `source_lines` counted it as 0. The leading `::` was never the trigger (LOS-129).
- Fix rake files that produced no unit. A file holding non-ASCII text was dropped whole when the process default encoding was not UTF-8; rake sources are now read as UTF-8. String task names (`task "name" => :environment`), parenthesized and braced signatures (`task(name: :environment)`), signatures split across lines, definitions joined with `;`, and a file starting with a byte order mark are now parsed.
- A task spec that describes a rake namespace (`describe "ledger"`) now links to every `ledger:*` task and records `rake_namespace`, and one that describes a task links to that `rake_task` unit.
  A task-shaped describe that names neither is kept as the description, with no edge to a unit that does not exist.
- Fix a rake task reopened or enhanced in a second file, which left that file mapped to nothing in the dependency graph. Every file that defines or enhances a task now maps to its one unit, so the file counts as covered and a change to it reaches the task. `woods:validate` expects a node's `source_paths` in `file_map` rather than only its `file_path`.
- Scale the publication source recheck's time budget with the work the capture recorded (50 ms per visited file plus one second per 4 MiB hashed, floor 10 s, ceiling 120 s). A loaded machine refused an otherwise correct extraction with `scan_time_budget` during final verification; the file and byte caps still bound the work, and reader scans keep their wall-clock budgets.
- Boot and retrieval diagnostics now redact database connection details in every place they appear.
  That covers the MCP servers' boot messages, `woods_status`, tool error responses, task records and their logs.
  One helper, `Woods::DiagnosticRedaction`, applies the same rules at each of these sites.
  The pgvector schema setup error no longer carries the database adapter's error as its cause.
  Registered connection values are removed whole, overlapping ones included.
  They and the other rules are matched against the original text, so a registered `password` cannot hide `password=x`.
  A registered URL's password given as a query parameter, such as `?password=x`, is registered as well.
  Unquoted values that hold punctuation, host names in PostgreSQL and MariaDB errors and invalid UTF-8 are covered.
  Store, boot and reload errors with a redacted message no longer keep the error they translate as their cause.
  A Qdrant URL that the parser rejects is left out of its error message.
  Any other URL loses its whole credential run, through the last @ before its host.
- Every unit published from configuration source now passes through the
  same credential redaction. `scheduled_job` units built from a Ruby or
  YAML schedule source (`config/initializers/sidekiq.rb`, `config/schedule.yml`)
  and `concern` units built from a module declared in `config/initializers/`
  published the file verbatim, so a Redis URL or an API key beside the
  schedule or the module reached the index. A `redirect(...)` route now
  redacts the userinfo of its target in `metadata.redirect_target` and in
  the unit source. The Ruby guard also withholds a generated-looking literal
  (a long run mixing letters and digits) assigned to any key the YAML
  extractor treats as sensitive (`pepper`, `key_derivation_salt`,
  `encryption.primary_key`, `*_webhook`), not only credential-named keys;
  readable settings under those names (`key: '_session'`) are kept. YAML
  mapping keys that read as generated tokens are published as `[REDACTED]`,
  so a mapping keyed by secrets no longer lists them in `key_paths`.
- A controller filter declared unconditionally twice in one file, for example `before_action :x` and later
  `prepend_before_action :x, only: :show`, now records the later declaration's `line`, the one Rails keeps,
  in `metadata[:filters]` and in request flows; when a declaration of that kind and name is conditional or
  deferred (such as an inactive `if false` redeclaration), `file` and `line` are omitted instead of guessing.
- The Redis session tracer store now writes each request in one MULTI/EXEC transaction: the append, the per-session trim, the TTL and the recency-index entry. They used to be separate commands, so a crash or dropped connection between them could leave a session list with no TTL, kept forever, or one the index never named, never evicted.
- Service, mailer and job reference scanning is linear in the size of the source again. The scan read character offsets from each match, and a character offset into a UTF-8 string is counted from the string's start, so ordinary text took quadratic time: a 1.5 MB file spent about 20 seconds in dependency extraction. Positions are now byte offsets, and the references found are unchanged.
- Remove the payload seeded for an incremental run or targeted refresh that is refused with a source-reference `RebuildRequired` (an older cache format or a changed `source_reference_callers`). The refused generation is never published, so the seed only occupied a hard-linked copy of the active payload until the next run replaced it. The active payload is never touched.
- Woods excludes `regexp_parser` 2.13.2, so a fresh install no longer fails when an MCP server defines a tool.
  That release made `Regexp::Syntax::Base.implements` private,
  and `json_schemer`, which the `mcp` SDK requires, raises `NoMethodError` while loading.
- A successful `reload` of the Index MCP server now clears the boot hydration failures of the stores it replaced.
  A store that could not be read at boot used to keep `codebase_retrieve` refusing (`phase: 'boot'`) until a restart.
  `woods_status` kept reporting `bootstrap.status: degraded` after a reload had swapped in readable stores.
  A failure of a store the reload did not replace stays recorded, and the status now names it.
  A degradation from an unreachable provider is left as it is.
- Git `change_frequency` no longer reads a file renamed inside the 365-day window as `:new` when its content is
  older than the window.
  A creating commit that also deletes a path is read again with git's rename detection (one extra `git log`
  over only those commits), and a rename is followed back to the commit that created its source.
  The source is looked up only in the history that reaches the rename's first parent, and a file a merge brings
  in is followed into the merge's other parents.
  A file created inside the window and renamed later stays `:new`.
- `codebase_retrieve` now reports a blank (whitespace-only) or oversized query as a typed `unsupported_argument` error naming the `query` argument, the same way it reports an invalid scope, instead of failing with a generic internal tool error.
- A reused `Woods::Extractor` instance no longer leaks one run's state into the next. A full extraction no longer keeps the previous run's results, so an extractor the configuration had since disabled, such as `rails_source` after turning off `include_framework_sources`, no longer has its earlier units written. An incremental or refresh run no longer sees the previous full run's in-memory results, which could make `SUMMARY.md` report stale totals.
- A reused Extractor no longer keeps the previous run's answer to "is this directory a symlink". A directory that became a symlink between runs now resolves to both spellings of its paths, as a fresh instance does.
- Strip the leading `::` from recorded constant targets. `has_many :versions, class_name: "::Depot::CrateVersion"`, a factory `class: "::Depot::Crate"`, a `serializer: ::Depot::LabelSerializer` option, `include ::Depot::Weighable` in a concern, and `"::Depot::Crate".constantize` now target the unit's own identifier (`Depot::CrateVersion`) in edges and metadata. A concern written `extend ::ActiveSupport::Concern` no longer records an edge to `::ActiveSupport::Concern`. Run a full extraction to replace the affected edges.
- A route file with an invalid UTF-8 byte (a stray Latin-1 byte in a comment) no longer fails the routes extractor. The read refused the file with `ExtractionError`, which dropped its `route_file` unit and marked routes as failed, so every incremental routes re-run aborted publication. The file is now read like other host source: the bad byte is replaced with U+FFFD and the unit is kept.
- A literal path in a feature, system or request test is matched the way Rails routes it: among the routes it fits, in route order, using the subdomain the file names (`host!`, `Capybara.app_host`, a `subdomain:` option, or a helper from `config.test_subdomain_helpers`). When the subdomain is unknown, one static route wins over `/:param` and `*glob` routes; anything still undecided is recorded as `routes_ambiguous` with no edge.
  Paths inside `redirect_to`, `have_current_path`, `assert_redirected_to` and `assert_current_path` are recorded as `routes_asserted`, not as exercised.
- `RouteExtractor` now emits a unit for every route that dispatches to no controller action, instead of dropping it: mounts, `redirect(...)` routes, and Rack endpoints. Each carries `metadata.kind` (`mount`, `redirect`, `rack_endpoint`) and what it points at (`metadata.app`; `redirect_target`, which is `"dynamic"` for a block, and `redirect_status` for redirects). The kind is appended to the identifier (`"ANY /cable (mount)"`, `"GET / [subdomain=www] (redirect)"`), so controller-route identifiers and units are unchanged. These units emit no `route_dispatch` edge; an engine mount links to its `engine` unit with `via: :mount`. A controller route whose action is a dynamic path segment (`get 'pages/:action', controller: 'pages'`) is skipped: Rails defaults its action to `index`, and the route was emitted as that action with a false `route_dispatch` edge.
- `lookup` no longer shows an empty `routes_without_action` for a controller whose every route has an action.
  A key the unit file itself carries is dropped when the generation flags nothing, a blank action name in
  the graph analysis is not listed, and the Markdown, Claude and plain formats skip an empty metadata object as
  they skip an empty list.
- Avoid Ruby's Fiddle warning when a Ruby 3.4 or later bundle omits the optional gem.
  Woods uses the existing payload flush fallbacks when Fiddle is unavailable.
- Count Capybara `scenario` blocks in a test mapping's `test_count`.
- The table of dispatch-rule scopes a process keeps between extraction runs was keyed on two configuration values, while the named matchers also read the documentation, config-file, GraphQL document, JavaScript, test-support, external-consumers and Rake task paths when they match. Changing one of those in the same process (a watch daemon, a long session) could leave a newly covered file classified by the old configuration and skipped. The table is now keyed on the whole extraction-shaping configuration fingerprint, so any such change starts a new table.
- A model unit's `scopes` no longer lists a nested model's scopes, and verifies only names the live class answers.
  It listed every `scope` call in the file, including those under `if false` or inside a method body.
  A declaration span (`kind: scope`) on any of them was published as `verified`.
  Each `scopes` entry now carries `confidence`.
  It is `verified` when the call is inside the model's own class declaration and the live class answers the name.
  The live class must answer it as an Active Record scope of its own, not as a class method or an enum scope.
  A name is an enum's scope only when that enum's whole `V` and `not_V` family answers as scopes.
  The method-friendly aliases Rails 6.1 and later define (`in_progress` for `in-progress`) form a family too.
  An explicit scope named for a value of an enum with `scopes: false` is therefore `verified`.
  Every other entry stays, `static`, and its declaration span is `static` too.
  A nested model's scopes appear on the nested model's unit.
  The live check cannot tell which call defined a name.
  So a dead declaration reads `verified` when a concern defines a live scope of the same name.
- Reuse generation-owned key-only lexical postings in scoped retrieval while preserving subset scores and ordering, avoiding scoring unrelated units for selective or absent terms without retaining their document payload in detached views.
- `search` ranks identifier matches by match quality: the exact identifier, then an exact short name (the last `::` segment, a table's name after `table:`, a path segment, a route's path rather than its HTTP verb), then prefixes, then other matches, shorter names first. The order no longer depends on type directory or summary order, so it is stable across generations of the same source, and a broad query no longer pushes the exact name or its table off the page. `IndexReader#search` takes `max_scan:` for one call, so an in-process caller can size the deep-field budget to the index, and a deep search reports `scan: { scanned_units:, candidate_units: }`. The MCP tool keeps `WOODS_SEARCH_MAX_SCAN`.
- Deep-field `search` (`fields: ["source_code"]` or `["metadata"]`) no longer stops after a fixed 500 unit files. By default it reads every candidate unit in the requested types, so a mid-size index is searched completely, and stops early only past 256 MiB of unit JSON or 10 seconds. Before, a search over a ~11k-unit index read about 4% of it and answered 0 results that agents took as absence. `WOODS_SEARCH_MAX_SCAN` still overrides, now as an exact unit count that replaces both caps. A stopped scan's JSON `scan` reports `scanned_units`, `candidate_units`, `total_units`, `scanned_bytes`, the `budget` and `limit_hit`; its hint names how much was read and `WOODS_SEARCH_MAX_SCAN`, and says plainly that zero results is not evidence of absence. Completeness stays `partial`/`scan_budget`.
- `search` no longer reports `result_limit` as its stop reason when it also skipped an unreadable or corrupt unit. The completeness block now keeps `unreadable_or_corrupt_source` and its repair hint, and still sets `has_more` when a match beyond the page was found.
- A model on a second database now gets its own table's indexes and foreign keys in its schema header comment.
  The header read them through `ActiveRecord::Base.connection`.
  A `connects_to` model therefore showed the default database's table of the same name, or no sections at all.
  The header and `metadata[:foreign_keys]` now come from one foreign key read, so they cannot disagree.
  The model extractor's index and foreign key reads now go through `model.connection_pool.with_connection`.
  `model.connection` kept the connection leased to the worker thread for the thread's life.
  With concurrent extraction and a one-connection pool, the tables worker then timed out.
  That run published a generation without the second database's tables.
  Before Rails 7.2, Active Record's own schema reads still lease the connection that way.
  A header section whose read fails now prints `Indexes: unknown (could not be read)` or the same for foreign keys.
  Before, a failed read looked like a table with no indexes.
  A table that truly has no indexes or foreign keys still prints no section.
- `rake woods:seed` seeds again instead of always running a full extraction.
  The task holds the target index's writer lock, and the seed's incremental run in `<output>.seed-<pid>` was
  refused for writing a directory that lock does not cover, so every seed fell back and the task still exited 0.
  The staging run now publishes under its own directory's writer lock.
  If that run no longer owns the lock when it finishes, the seed fails with the lock error instead of falling back.
  A fallback prints `Not seeded, ran a full extraction instead: <reason>`, with no absolute host path in the reason.
- Class-discovered serializers whose source cannot be resolved get a nil
  `file_path` instead of a fabricated `app/serializers/` path, so an
  incremental run no longer prunes a unit a full extraction still emits.
- A full run now builds `skipped_files.json` from the same path set an incremental run uses, the dependency graph's registered paths. A secondary file of a multi-file library unit is no longer listed as skipped by a full run while an incremental run omits it.
- An incremental run re-extracts view components when a Slim sidecar template changes. Sidecar detection already recorded a `.slim` template in `sidecar_template`, but the incremental trigger recognised only the engines Woods scans, so adding, moving, or deleting a Slim sidecar left that field stale until the next full extraction.
- Capture temporal snapshot identities using each extracted unit's type, preserving
  distinct GraphQL and framework/gem-source types within an extractor family.
  Retained historical snapshots keep their recorded types; comparisons across the
  correction can report the old identity deleted and the corrected identity added.
- Preserve concurrent Solid Cache session records while another writer is completing its first admission, initialize session activity before publishing TTL-enabled admissions, and prevent pre-clear admissions from retiring newer sessions.
- A full extraction on an unchanged tree no longer aborts with `Source-reference input was not captured` when the machine is under load. The source capture that runs before boot gave up after a fixed 10 seconds and kept only the files it had hashed by then. The walk visits `app/` before `lib/`, so a slow capture on a large application dropped late `lib/` files, and the source-reference pass then refused the run. The capture now gets the same 120-second ceiling as the publication recheck, in both the `woods-extract` launcher and an in-process `woods:extract`. The file and byte caps still bound its work. A capture that genuinely stalls past the ceiling still refuses publication, and an input that changes or vanishes during the run is still refused. When the capture is incomplete, the refusal now names why, for example `scan_time_budget (120.0-second cap)`, instead of reading like a race on one file.
- An invalid byte in a source file no longer disables the source line map for the whole unit. The byte now affects only its own line, and the rest of the unit keeps real file line numbers.
- A fixture class under `spec/lib/` whose file name ends in `_test.rb` is indexed as a `test_support` unit of kind `class`; only `spec/**/*_spec.rb` and `test/**/*_test.rb` are test files.
- A controller or mailer filter whose `only` scope a `skip_before_action ..., except:` narrowed now publishes the
  actions both scopes name in `metadata[:filters]` `only` (an empty list when they share none), instead of every
  action either names. Request flows read that list, so they no longer show the filter on actions Rails skips it
  for. Run a full extraction to refresh retained indexes.
- AASM and state_machines events are no longer merged or dropped. Event blocks were found by matching keywords on each line, so a `do` in a comment or a string, a method named `class` (`object.class`) or a `:begin` symbol opened a block that nothing closed, and the next event's transitions were folded into it; an `end` with trailing content (`end # pay`) did not close the event. Events and their transitions are now read from the parsed source, so block boundaries come from the parser, and a transition's `from`, `to` and `guard` come from its arguments: a `guard:` in a comment or string inside the transition's block is no longer taken as its guard. `self.transitions` is read like `transitions`. AASM events are read only inside `aasm` definitions, a `do ... end` block, a forwarded `proc { }` or `Proc.new { }` literal, or a forwarded lambda literal that accepts the one argument AASM's `instance_eval` passes (`->(*) { }`, `->(dsl) { }`), and only from the calls the definition runs as it is read, receivers and arguments included (`event(:pay) { ... }.tap {}`), and blocks Ruby runs once at once (`tap`, `then`, `yield_self`, and `instance_eval` or `instance_exec` on the definition itself). A lambda the definition does not run (assigned to a variable, forwarded to a callback, or passed as a callback option such as `after: -> { }`), a `rescue` clause, a loop body and a `defined?` operand declare nothing: an `event` or `transitions` call in a callback block (`after_all_events { ... }`, an event's `after { ... }`), a `define_method` block or a method body is not a declaration. An AASM model whose source does not parse still uses the line scanner, which now ignores comments and strings and keeps an event open at end of file with the transitions read so far.
- `woods_status` now answers a bounded, degraded report when `generation.json` is malformed or has an invalid shape, instead of the generic corrupt-artifact refusal. The report sets `ready: false`, `index.state: unusable_publication` and an `index.diagnostic` that points at `woods:validate`. No payload is guessed, and every other tool keeps refusing an unusable publication.
- The first `woods_status` no longer waits on the RubyGems update probe. A missing or expired cache entry is answered at once from the last cached result and the probe runs once in a bounded background thread. `server.update` carries `pending: true` until the probe lands, then the usual `checked` and `latest_version`. No new network requests are made, and `WOODS_NO_UPDATE_CHECK=1` still disables the probe.
- Both stdio MCP servers now run the SDK transport through `Woods::MCP::StdioTransport`, which answers a frame that is not valid UTF-8, or whose JSON escapes decode to invalid UTF-8, with the JSON-RPC parse error (-32700) and keeps serving; previously one such frame ended the process with status 1. Frames are refused, never rewritten.
- A string `describe` or `feature` title is read to the quote that opened it. The subject stopped at the first quote of either kind, so `describe "Account's settings page"` became the subject `Account`, a constant path that minted a phantom `:test_coverage` edge. An apostrophe in a double-quoted title, or a double quote in a single-quoted one, now stays in the description.
- An incremental run with a bounded blast radius (`incremental_blast_radius_depth` of `:structural` or an Integer) now reassembles the flow of every previously published controller inside the flow assembly radius, whether or not the bounded radius re-extracted it. Before, a controller a few code references from the change kept the flow document it had, though a full run would rebuild it (#961). The unbounded default already re-extracted those controllers, so its flows are unchanged.
- A pipeline task that finished just before its server process exited is no longer reported as `failed` by a reader that had read it while it was still `working`. The reader now re-reads the record under the task's own lock and leaves it alone unless it is still `working` for the same dead producer.
- A test file that calls `host!` no longer reads translation keys, event names or other dotted strings as hosts, and a `subdomain:` attribute given to a factory or model call is no longer read as a request host. Only strings ending in a host-like last label (`.test`, `.com`, `.localhost` and similar) count as hosts read from data, so fewer spurious `exercises_route` edges are added.
- Map feature specs without phantom coverage edges (#677). A string describe that is not a constant path (`RSpec.describe 'Widget checkout'`) no longer becomes `subject_class` or a `:test_coverage` edge to a model that does not exist; it is stored as `metadata[:description]`. A task-name describe (`'ledger:rebuild_balances'`) under `spec/tasks/`, `spec/lib/tasks/`, or `test/lib/tasks/` still names its rake task. Capybara `feature` / `RSpec.feature` blocks are read as example groups; a quoted feature title is always a description. Specs under `spec/features/`, or outside every typed directory with a `feature` block or `type: :feature`, get `test_type: :feature` instead of `:unit`; `type: :system` there gives `:system`. Constant-form describes produce the same output as before.
- Treat a `through` association whose source is polymorphic as an interface. `has_one :referrer, through: :account_referral, source: :referrer` over a polymorphic `belongs_to :referrer` recorded a `has_one` edge to `Referrer`, which names no single class. It now follows the polymorphic `belongs_to` rule: the name joins `metadata[:polymorphic_interfaces]`, and an edge is emitted only when the application defines a constant of that name. A `source_type:` option names one concrete class, so `has_many :tagged_posts, through: :taggings, source: :taggable, source_type: 'Post'` keeps its `has_many` edge to `Post`.
- State machine `transition_callbacks` now describe the method body Ruby runs, as model callbacks do.
  The method was found by name in the model file, so a method defined twice reported the discarded definition.
  A same-named method in a class earlier in the file could be read in place of the machine's.
  A prepended module was not read at all, so its override reported the class's own body.
  The loaded class's `source_location` now picks the definition, and a `super` in it continues into the next body.
  A prepended `app/models` concern now joins the analysis source.
  Same-name definitions on one line are told apart as model callbacks' are.
  A body outside the model file and its concerns gives `unanalysed: not defined in the model or its concerns`.
  A class that is not loaded gives the new reason `class not loaded`.
- `dependents` and `dependencies` now say when the identifier is not in the index. The text renderers (markdown, plain, claude) dropped the not-found message, so a misnamed unit returned a bare heading that read as "nothing depends on this". The structured payload was already correct (`found: false`) and is unchanged apart from the new `suggestions` list.
- `dependencies` and `dependents` text output no longer prints a row under a sibling it has no edge to (#1041).
  This applies to the Markdown, plain and Claude formats.
  Each row now sits under a listed row one depth shallower whose `deps` name it.
  A row whose parent is not listed (filtered out, or on another page) is printed at the top level with its depth.
  JSON output, row order in the payload, depths and counts are unchanged.
- Test-mapping and controller dependency edges no longer name typed units that do not exist (woods#809). A Minitest integration or system test class names a scenario (`FollowPagesTest`), so it becomes the unit's `description` and links no `test_coverage` target, unless its suffix names a unit type (`UsersControllerTest`). A helper subject (`SessionsHelper`) is linked as the `poro` the PORO extractor publishes, not a `model`. A controller's template render (`render "static_pages/home"`) no longer publishes a `view` edge: no unit has that type, and which `view_template` the spelling reaches depends on the files present, which a controller re-extraction does not track. `metadata.action_facts` keeps each render as written.
- Embedding dump retention (`dump_retention_count`) now counts only dumps that were promoted to `dumps/latest`. A dump left behind by a run that failed or was killed before promotion used to take a place in the window, so a few leftovers could delete promoted dumps early. Each promoted dump now carries a `.promoted` marker; a dump without one is kept out of the count and removed only after it has sat untouched for 24 hours, so a writer still dumping in another process never loses its directory. Dumps written by an earlier Woods (the unmarked ones older than the first marked dump) are marked once, the first time retention runs, and `dumps/.promoted_markers_migrated` records that this happened. The list of dumps to mark is written first (`dumps/.promoted_markers_migrating`), so a migration that fails or is interrupted partway resumes with the same dumps. While any of them is less than 24 hours old the migration waits and nothing is pruned, since a fresh unmarked dump may be another writer's still being written.
- Say when a full extraction could not read the database schema, instead of publishing models without columns (or
  no models at all) as if that were the application. This happened in a fresh worktree or a new clone before
  `bin/rails db:prepare`, or with the database server down. The manifest records `schema_readability` per
  database (`readable`, `unreachable`, `empty`); models Rails itself defines are not counted. `woods:extract`
  prints a warning naming each database and the fix, and `woods:validate` lists it. Incremental readiness
  reports `needs full extraction` for such an index, and an incremental run or refresh that would rewrite
  models or table units while the live database cannot be read refuses instead of emptying them.
- An incremental run now resolves a controller's `unresolved_renders` entry when the component it names is created outside the component directories. Any Ruby edit re-extracts the controllers that still hold an unresolved render, and only those, so the result matches a full run without re-running every controller.
- `woods_status` no longer names a latest version it never checked. With `WOODS_NO_UPDATE_CHECK=1`, or when the registry probe fails, `server.update.latest_version` is null and the new `checked` field is false; it used to repeat the installed version.
- A controller route drawn `via: :all` (`match '/404', to: 'errors#not_found', via: :all`) is now recorded as `ANY /404` with `http_method: "ANY"`, the convention mounts and Rack endpoints already use, instead of `GET /404`. Its source line reads `match '/404', to: 'errors#not_found', via: :all`. Test mappings exercise such a route with every verb (`post "/404"` and `get not_found_path` both resolve to `ANY /404`). Readers that keyed on `GET /404` for an any-verb route find it under `ANY /404` in the next generation (LOS-125).
- A view component's sidecar template now appears in the dependency graph's `file_map` and in the component's `source_paths`, so blast-radius and change-impact tools see a template edit as a change to the component. The component keeps its Ruby file as its primary path. Editing or deleting the template refreshes the component and leaves it published.
- A view component now reads every sidecar template for its `render` edges: variants such as `card_component.html+phone.erb`, and any template file in the sidecar directory, not only `<name>.<ext>` and `<name>/<name>.<ext>`.
- The reload policy now classifies `Rakefile`, `config.ru` and root gemspecs as restart triggers, and the watch daemon restarts for any Ruby under `config/` its own process loaded at boot (a helper required from the Rakefile or `config/application.rb`), with the boot snapshot fingerprinting those helpers so a supervisor restart reconciles the change once; previously such a change was captured for freshness but the resident daemon kept serving the values the file no longer set. The reload-policy change refreshes the freshness rules fingerprint: run one full extraction after upgrading to re-establish the baseline.
- A managed watcher stopped in the middle of an extraction no longer leaves its extraction lock or its claim behind.
  It could not finish its shutdown inside the launcher's 10 s shutdown timeout, so its guardian killed it before it
  released `extraction.lock` and `watch_claim.json`. A replacement container then parked with
  `owner_on_other_host` until a manual `woods-watch --recover-claim`, and once the claim was cleared its watcher
  still reported `contended` for the lock's 600 s stale window, because a lock from another host is judged by age
  alone. The launcher now retires both, lock first, so a successor that finds no claim is not then held by the dead
  watcher's lock; each step runs even when the other fails. It retires `extraction.lock` through the lock's own
  guarded capture-then-check (new `PipelineLock#retire_gone_holder`), only when the lock records this host and the
  pid that attempt reported, that pid is gone and its process group is gone; a lock a successor wrote meanwhile is
  put back, and a lock naming another host or pid stays however old. It retires the claim under the claim
  coordination lock, only when the version 2 claim was recorded on this host by that pid, that watcher's process
  group is gone (on Linux, unreaped zombies count as gone), the lease lock is free and the claim names it, and the
  claim did not change before the removal. Any other claim, including one from another host, stays where it is,
  and neither the claim sidecars nor the lock's guard file are touched. `docs/WATCH_DAEMON.md` now states the stop
  budget (13.5 s for the launcher, 17 s for Puma's stop hook) and the outer stop grace a container supervisor needs;
  Compose's default 10 s is shorter.
- A managed watcher whose index is bind-mounted into a container can now be recovered after that container is
  removed without a clean stop. Claims bound ownership to the lease file's device and inode as the writing process
  saw them. On a bind mount those numbers are not stable across mount sessions or between a container and the
  host, so `woods-watch --recover-claim` from a later session refused with `owner lease inode changed`.
  New claims record `lease_version: 2` and a random `lease_id` written inside the lease file; recovery and
  same-host takeover compare it through the descriptor that holds the lock, so a deleted and recreated lease is
  still refused. A version 1 claim is recovered with its exact token and a free lease, whatever device and inode
  it recorded. A launcher parked behind another host's claim now reports `owner_on_other_host` and prints the
  owner host, pid and the exact recovery command, and every recovery refusal names its next step. No message
  prints the token; refusals that need manual recovery name the "Manual claim recovery"
  section of `docs/WATCH_DAEMON.md`. A replacement container still never takes over another host's claim on its own.
- The watch daemon now builds a first index for a small application.
  With no generation published, startup ran an incremental extraction unless more than 50 actionable files changed.
  The extractor refuses an incremental run without a baseline, so the watcher stayed degraded at generation 0.
  Startup with no generation now runs one full extraction, whatever the file count, including an empty tree.
  A `generation.json` that cannot be read no longer starts a full extraction the writer would refuse.
  The watcher stays degraded and names the file and the restore step.
- The watch daemon now restarts for a live edit to a Ruby file the once loader owns (`config.autoload_once_paths`) instead of reloading and publishing a unit whose source is fresh but whose runtime-derived validations and callbacks are stale; a once-owned change found at startup is reconciled in place. An escalated restart's degraded reason now names the paths behind it instead of an empty trigger list.
- The watch daemon no longer runs a full extraction per batch the watcher splits a burst of changes into.
  Under polling, a checkout or pull touching many files and an initializer could arrive as three batches.
  That cost two storm full runs, a restart and a third full run, each publishing a generation.
  Before a full extraction the daemon now compares restart inputs on disk with its boot snapshot.
  A restart input changed since the boot restarts the daemon at once, carrying the batch.
  A batch whose bytes the published generation already captured no longer counts as a storm.
  Once the boot has finished, a restart input rewritten with the bytes the boot read no longer restarts the daemon.
  Examples are `db:prepare` dumping an unchanged `db/schema.rb`, a stash round trip, or `bundle check`.
  `bundle check` in another container touches the lockfile without changing it.
  It used to cost a restart and a full extraction each time, and sometimes two restarts.
  A change made after a full extraction started still costs a restart and a second full run.
- A watcher restarted inside the same container now starts again after a crash. A restarted container keeps its
  hostname and reuses its pids, so the claim the killed watcher left could name the pid of the new watcher, which
  read as a live owner. The raw task then stood down and exited 0 on every start, and a managed launcher parked with
  `already_running`. A same-host claim naming the starting process's own pid is now stale unless a daemon in that
  process holds it, so a second daemon in one process is still refused. A raw `woods:watch` that stands down now
  prints one stderr line naming the claim's pid and host and the recovery step, instead of only `Watcher stopped.`.
- The managed `woods:watch` launcher now starts under a POSIX locale (`LC_ALL=C`) when the application root or its environment holds a non-ASCII character. Its guardian runs before Bundler and Rails, so its config read took the locale's US-ASCII encoding and parsing raised before the application started. The daemon's claim file is also read as bytes now, so a non-ASCII byte in it no longer raises past the stale-claim check.
- The watch daemon now reports `degraded`, naming the units and the reason, when reconciliation prunes a unit whose class the process still resolves (a once-owned subclass detached from its base by a main-loader reload), and keeps reporting it until the process restarts; the extractor logs each such prune. Previously the unit vanished silently behind a `running` status.
- A watch daemon stopped while a heartbeat retry was still extracting no longer forgets the paths that retry owed.
  Shutdown killed the retry thread after its bounded wait but did not wait for the kill to finish.
  The daemon then saved `watch_pending.json` before the killed cycle had put its paths back, so the file was empty.
  When another writer had published after the edit, the next start-up read the file as unchanged and never
  extracted it.
  Shutdown now waits for the killed retry cycle, as it already did for the watcher thread, before it saves pending
  paths and releases its claim.
- The watch daemon marks its status `cycle: "extracting"` (with `cycle_kind` and `cycle_started_at`) while a cycle runs, because the extractor publishes `generation.json` before the daemon can write the cycle's outcome. `woods_status` reports the cycle, the `published_generation`, and `status_behind` when the status names an older generation than the one published, so a reader no longer takes the previous cycle's record for the current one.
- A watch daemon that died without clearing its record no longer reports `state: running` beside `alive: false`. `woods:watch_status` and the `woods_status` MCP tool now derive `state` from liveness at read time: `dead` when the record names a same-host pid that no longer exists, `stale` when it is older than `stale_after_seconds`, `unverified` for a fresh record from another host the reader is not opted in to trust (`WOODS_WATCH_TRUST_FOREIGN_HOST`), and `running` or `degraded` only while the daemon is alive. The daemon's own last word is kept as `recorded_state` (`Status#report`).
- `woods:watch` no longer loses a stop request. A stop that arrived while a cycle was demanding a restart used to be overwritten, so the daemon reported `restart_required` instead of `stopped`; a stop now wins over a restart or the idle timeout, whichever lands first. A stop that arrived before the daemon had built its file watcher also used to reach nothing, and the watcher started afterwards kept the daemon running; that watcher is now never started.
- The generated `bin/woods-watch` names the complete command that changes its setup, for its own mode:
  `bin/rails generate woods:watch --operation update --mode <mode>`, plus the Procfile and Foreman command
  in procfile mode, instead of the bare `woods:watch --operation update`, which refuses without `--mode`.
  An existing wrapper with the old comment still repeats, updates and removes without a conflict;
  the next setup or update rewrites its comment.
- A watch daemon that was killed but never reaped (a zombie, common in containers whose PID 1 does not reap orphans) no longer reads as alive. On Linux, a same-host pid whose `/proc/<pid>/status` reports `State: Z` is now dead, so `woods:watch_status` and `woods_status` report `state: dead` with `alive: false`, and a new `woods:watch` reclaims the zombie's status and startup claim instead of standing down. Other platforms, and a `/proc` that cannot be read, keep the signal-0 check.
- A writer that resumes after its lock was taken over can no longer change a published generation (#1004). Every writer now stages its payload in a private `payloads/.stage-<n>-<token>` directory, so a takeover never deletes or reuses another writer's directory. Promoting the stage to `gen-<n>`, writing `generation.json` and pruning old payloads run only while the writer proves it still owns the lock, under the same guard a takeover takes. An obsolete writer stops at that point, removes its own stage and reports `Could not publish generation … no longer held by this writer`; the successor's payload, the current generation and pinned readers are unchanged.
- The same fence now covers `woods:clean` (each deletion), the snapshot store write after a full run (now made only after a successful publish), and the self-map (`woods:self_map`), which also stages privately and keeps its lock fresh with a heartbeat. A writer that holds the index writer lock for a different directory than the one it writes now fails instead of publishing unfenced.
- A writer waiting for the lock no longer hangs when the holder is stopped inside that guarded step. `acquire` polls the guard and gives up within the caller's own wait (2 s for the MCP operator tools and `woods_reload`).
- A direct `Extractor#refresh`, `#extract_changed` or `#extract_all` call, whose caller holds no lock, now takes the index writer lock for its publish step instead of publishing unfenced. It waits as the rake tasks do (`WOODS_LOCK_WAIT`) and does not publish if the lock stays held.
- Promoting a stage to `gen-<n>` is now made durable (the `payloads/` directory is fsynced) before the generation marker is written.
- Two extraction runs in one process no longer share a staging directory.
  Every run in a process finds the same held writer lock, and the stage was named after that lock's token alone.
  A direct `Extractor` call beside a locked writer therefore emptied the writer's stage and wrote into it.
  Whichever run published first then published a generation mixing both runs' files.
  Each run now stages as `payloads/.stage-<n>-<token>-<run>`.
  The run that publishes second is refused with `generation moved to <n> during publication` and removes its own
  stage.
- A child process forked while the parent holds the index writer lock no longer acts as its holder.
  The child inherited the lock object, its registry entry and its token, so it passed the publish fence.
  It could also delete the parent's live lock, for example by leaving a `with_lock` block after a `fork` without a
  block.
  Ownership is now bound to the process that acquired the lock.
  In a child, the lock is not found for the index, its fence refuses, its heartbeat does nothing, and its release
  leaves the lock file alone.
  A staging directory likewise belongs to the process that created it.
  A child forked during an extraction or a self-map publication used to remove the parent's stage as it unwound
  the run's cleanup or failed to publish, so the parent's own publish then failed.
  The child now only forgets the inherited stage.
- Every recorded-pid check now gives the same four answers: alive, dead, zombie or unknown (#1002). A pipeline lock, a supervision record or an MCP task whose same-host process has exited but was never reaped (a container whose PID 1 does not reap) is now treated like a dead one: the lock is taken over at once, the record can be pruned and the task is marked `failed`. Unknown liveness (a pid on another host, or `EPERM` with no readable `/proc` status) never triggers a takeover on its own; the lock still expires by age, and a task still fails after the 24-hour grace window.
- The `pipeline_extract` and `pipeline_embed` operator tools now lock the index directory the server serves and write into that same directory. They used to lock `config.output_dir`, which could differ from where the server was reading.

### Performance

- The Index MCP server answers `initialize` before it warms its caches. The reader warm-up and the lexical corpus build run on one background thread that starts once the handshake response is on the wire, so the handshake takes under a second on any index size instead of 9-13 s on ~11,000 units, inside the 5 s probe after which Claude Code records the server as rejecting `initialize` and connects only on a later pass. A tool call that arrives during the warm-up waits for it (`WOODS_MCP_HYDRATION_WAIT_SECONDS`, default 30) and then answers from the warmed caches; after a failed warm-up it answers from the cold reader. Past the cap it waits on nothing the warm-up holds: reader-backed tools answer from the cold reader, and lexical `codebase_retrieve`, whose corpus is what the warm-up is building, answers a non-error, retryable `warming` result with no sources (`structuredContent.data.status: warming`, `retryable`, `retry_after_seconds`); never an error or a partial result. A `reload` or a newly published generation during the warm-up does not queue every other call behind it: the warm-up yields its generation pins and restarts on the new generation. `woods_status` reports the warm-up under `hydration` (`state`: `warming`, `ready` or `failed` with the error, plus `warmup`, `started_at`, `finished_at` and `duration_seconds`); `bootstrap` is unchanged. A warm-up exception is captured into `hydration.state: failed` and the server keeps serving. The self-map server benefits on every launch that finds a built map; a first launch still builds the map before the server starts.
- `woods:embed` and `woods:embed_incremental` write each batch's metadata records inside one metadata-store transaction. On SQLite that is one journal commit per batch (32 records by default) instead of one autocommit per record, which was the fsync-per-row cost behind slow incremental runs; and a batch whose embedding fails after its records were stored now rolls those records back instead of leaving partial rows. Metadata stores gain `#transaction`: the SQLite adapter wraps the block in BEGIN/COMMIT (joining an open transaction), the in-memory adapter and the Interface default simply yield. The transaction spans the whole batch, provider call included, so the SQLite write lock is held for the batch's duration: the indexer is the store's only writer and pipeline runs serialise on the pipeline lock, and in SQLite's rollback-journal mode an open write transaction does not block readers such as the Index Server's retrieval, only the commit itself does, within `busy_timeout`.
- Extraction blanks a unit's comments once per run instead of once per scanner. The model-name, service/mailer/job reference, config-read and route-helper scans each re-walked the syntax tree and copied the source, up to eight times for a controller or component; the result is now kept in the run's parse cache (eight scans of a 1,500-line source: about 30 ms before, 9 ms after). A full extraction also no longer deep-copies the metadata of units that have no source references. Extraction output is unchanged.
- Within one incremental run, a type's `_index.json` is rebuilt from the entries the run already derived: a unit file whose bytes are unchanged is hashed instead of parsed and re-serialized. When a run rebuilds the same type's index more than once (controllers after the flow pass, for one), the later rebuilds reuse the entries. The directory listing still decides which units exist, and nothing is carried between runs. A table re-run also reads the published table units once instead of twice.
- Three per-file costs that scale with unit count rather than code shape, measured on an 11,000-unit app whose container filesystem made them 3–34× their testbed cost: (1) a full extraction no longer seeds the new payload with hardlinks to the previous generation's unit directories, since it rewrites every unit of every family it extracts and sweeps the rest (families the configuration gates out, such as `rails_source` with `include_framework_sources` off, are still carried forward); (2) the publication recheck reuses the capture's identity for any file whose device, inode, size, mtime and ctime are all unchanged, so an untouched tree is re-stat'd rather than re-hashed — a changed file, or a capture handed off from the launcher process, is hashed as before; (3) `AtomicFile.write` opens its temp file directly with the final permissions instead of through `Tempfile`, and creates a missing directory on demand rather than checking for it on every write: four system calls per file instead of eight. Published payloads are byte-identical.
- Framework and gem source extraction skips its option-constant, documented-option and DSL regex scans over a file that cannot contain a match (no `_OPTIONS`/`VALID_`, ` - `, `dsl`, `:call-seq:` or `class_methods` text), and tests a line for `def` before the definition pattern. The patterns backtracked through every word of every framework file; the family was two thirds of extraction CPU on the dummy application (119 of its 158 units) and so of every oracle extraction in the incremental-equivalence harness. Output is unchanged.
- One-file incremental extractions spend less time on work that does not depend on the change. On a generated application with about 10,000 units in packs, a one-file model edit dropped from about 24 s to about 18.5 s, an added model file from about 16 s to about 11.3 s, and a deleted one from about 25-26 s to about 19.5-20 s; on a generated application with about 9,000 units, a one-file service edit dropped from about 15.4-16.3 s to about 13.5-14.6 s. The changes:
  - A model edit re-runs the table extractor only to re-derive which model owns each table. With no schema dump or migration in the change set, the live schema is the one the published table units were read from, so their columns, indexes, foreign keys and primary key are reused instead of four schema queries per table. Ownership still comes from the live catalog, and a table the published units do not hold is read live.
  - The controller extractor builds its routes map and its route helper map on first use, so reconciling controllers in an incremental run no longer walks every route twice.
  - `DependencyGraph#pagerank` is memoized until the next registration or removal, so writing the graph and analysing it rank it once. Source and documentation references list typed identifiers without serializing the whole graph (`DependencyGraph#typed_identifiers`).
  - Source capture matches each path against the dispatch rules once per run instead of twice, and memoizes path relativization against the bundle's gem roots. The route extractor asks git only about named route files.
- Every extraction serialized the dependency graph three times through a deep copy (the published file, the structural analysis and the summary read the same serialization): the internal readers now share the memoized serialization (`DependencyGraph#to_h(detached: false)`), the public `to_h` still returns a copy the caller may change. The dispatch rules' classification of a path, matched for every file at source capture, is kept between runs in one process for one rule set and configuration (`SourceInputs::Scopes.shared_rule_scopes`), so a resident process classifies a tree once. The in-memory vector kernel accumulates four products per loop iteration, in index order, so scores are unchanged and a 12,000 x 768 search measured 574 ms to 462 ms per query. On a synthetic 5,173-unit application a full extraction went from 14.1 s to 13.3 s and a one-model incremental run from 5.0 s to 4.6 s before the rule-scope memo.
- The packaged Index server in lexical mode builds its corpus once: `Server.build` binds its reader and then warms the lexical retriever, instead of the bootstrapper warming a reader the server replaced at bind, which cost a second corpus build (about four to six seconds on a 6,000-unit index) on the first `codebase_retrieve`. `bind_reader` still discards any earlier snapshot.
- The published lexical snapshot rebuilds only what a new generation changed. The index reader's `each_unit` takes a consumer table of decoded units by unit file and file identity (device, inode, size, modification time): a payload seeded from the generation before keeps every unchanged unit file as a hard link, so the retriever decodes only rewritten files, reuses the documents of unchanged units, and reuses the whole snapshot when no unit the index reads changed. Token-cache accounting is unchanged, every answer equals a cold build, and the reader's symlink and identity guards run before any reuse. On the 11,038-unit self-map a one-file-change refresh went from 1.62 s to 0.56 s and a no-op publication from 1.60 s to the cost of one stat per unit file.
- Lexical retrieval tokenizes faster and builds its corpus with fewer allocations, with identical terms. The tokenizer scans for runs of letters and digits first and splits only the runs that hold an upper-case letter at their CamelCase boundaries, through ASCII patterns when the text is ASCII (10-19% less CPU over the self-map's 44,152 field values, checked term-for-term against the former whole-text splitting). The index reader opens each published unit through a String path and a single `lstat` instead of `Pathname#join` plus two stat calls, a third of a corpus scan's allocations; a cold lexical build of the 11,038-unit self-map went from 8.0 s to 6.4 s.
- The SQLite metadata store no longer rewrites a row whose type and JSON text are unchanged: the upsert carries a `WHERE` clause, so an unchanged `woods:embed_incremental` issues no write and no journal fsync per unit (500 unchanged re-stores: 710 ms to 26 ms in the audit's paired measurement; re-measured in this change). `updated_at` on both metadata backends is now defined as the last content change, and the in-memory store keeps the earlier stamp across an unchanged re-store the same way. A key-order-only difference in the JSON text counts as a change.
- Every analysis that reads a unit's Ruby source during a run (lexical nesting, the method table, callback sites, test examples, the PORO walker, scope and callback analysis, and the rest) now shares one Prism parse and one normalized syntax tree per distinct source, through a per-run `Woods::ParseCache`. On the 10,000-unit testbed a full extraction made ~36,000 parse requests for ~11,000 distinct sources; the model and controller extractors paid most of the repeats. The cache keeps a small window (`config.parse_cache_source_bytes`, 1 MB of source by default, `0` to disable) because holding every tree for the run doubled GC marking time and gave the saving back. `app_source?` also stops expanding paths that are already absolute. Published payloads are byte-identical. About 2s off a 47s full extraction on the testbed; `WOODS_PROFILE=1` logs the run's parse and reuse counts.
- Every unit's dependency scan rebuilt a set of all model names before looking for `constantize` targets; `ModelNameCache.model_name_set` now holds one frozen set per run, and a source that spells neither `constantize` nor `const_get` is not scanned at all. `SourceNesting.loader_roots` memoizes the expanded autoload roots a managed file is claimed against, and job discovery no longer reads and parses the file of every `ApplicationJob` descendant to admit a class its descent already vouches for. On a 7,753-unit application these were about a fifth of the wholesale job re-run of an incremental extraction, and the same share of every family's extraction in a full run; nothing extracted changes.
- The quick source freshness check stays within its 250ms budget and reaches `current` on small applications. It classified every configuration file with one or two `git` processes of its own (`check-ignore`, then `ls-files --error-unmatch`), which alone could use up the budget, so a check of an unchanged tree stopped part way and answered `unknown`. `GitSourceFilter` now reads the index and the ignore rules for tracked files once (two `git ls-files` calls) and asks Git about an untracked path only once; a root found usable is remembered for the process. The budget now covers the whole check, including reading the manifest, rather than only the walk. Path classification allocates less per file (directory prefix tests without building strings, a reused HMAC context, rake task entries parsed once). On a generated 363-unit app the quick check went from about 270-370ms, 10-26 `git` processes and `unknown` (91-100 of 177 recorded files verified) to 60-175ms, 2-4 processes and `current`. On a generated 4,625-unit app it stays at about 255ms with 2-4 processes instead of 295-370ms with 6, and still reports `unknown` with its `coverage` when the tree does not fit the budget.
- Resolve each lexical scope once per source-reference pass. The pass reuses a scope's ancestor chain and repeated constant lookups for the length of one run. With 1,200 component callers this takes the full-extraction pass from 1.8s to 1.0s. Extractors that load classes as they go keep unmemoized lookups.
- A Ruby edit no longer re-extracts every Phlex and ViewComponent unit, and a Ruby edit under a component or `app/views` directory no longer re-extracts every controller. Both families re-run only when the edit touched a constant their render calls resolve, or touched an ancestor of their classes. The constants an edit touched are read from the syntax tree of the file before and after. A method body edit, or a new class that nothing renders, re-runs neither. An edit that cannot be read as constant definitions (a path outside `app/`, a syntax error, `const_set`, `autoload`, a method named like a constant) still re-runs both. Output is unchanged, and the incremental equivalence suite holds a shadowing class, a retarget through a changed base class and an unreadable edit to a full extraction (#728).
- Parse and chunk large sources in one pass. The AST layer split the whole
  file into lines once per definition, and the chunker recounted the line
  breaks before every slice and the characters of every slice in progress.
  A 1 MB file with 35,000 methods took minutes to parse and now takes under
  a second; splitting a 1 MB chunk into 64-character slices drops from 14s
  to 0.3s. Output is unchanged.
- Scoped retrieval and discovery (`codebase_retrieve` and `search` with `packages:`/`source_paths:`) no longer read every metadata record on each request. The retrieval pipeline keeps one scope corpus per store bundle (`Retrieval::ScopeCorpus`): in semantic mode an immutable copy of the in-memory metadata store's records, kept while the store's new `snapshot_version` stands (SQLite reports none and keeps the per-request read); in lexical mode the index's own units; and the Index Server keeps the scope facts of the loaded generation, read once from the published units. Scoped answers are unchanged. On the gem's 6,139-unit self-map a `lib/` scope answers in 77 ms instead of 460-540 ms (lexical) and 150-175 ms instead of 560-580 ms (semantic), an empty scope in 15-21 ms instead of 38-58 ms, and a scoped Index Server `search` in 18-22 ms instead of 536-747 ms (identifier) and 83-90 ms instead of 792-849 ms (deep source), with lower warm resident memory in every mode. `MetadataStore::Interface#snapshot_version` (nil for an adapter that tracks no changes) is the new adapter seam.
- Building a package or source-path scope (`codebase_retrieve` with `packages:`/`source_paths:`, and the scoped Index Server tools) reads and validates each metadata record once. It used to deep-copy every record through a JSON round trip before validating it, validate the contributor records once for the package check and twice more per record for eligibility, then copy the eligible subset again; the scope's own store now makes the one copy it keeps. On a 6,139-unit index a `lib/` scope builds in about half the time and an empty scope in about a third, with identical eligible keys and records.
- A scoped lexical retrieval (`WOODS_RETRIEVAL_MODE=lexical` with `packages:`/`source_paths:`) no longer builds a second lexical index over the eligible records on every request. The pipeline's index, built once, now derives a view over the eligible keys: the BM25 statistics are recomputed over that subset and the tokenised documents are shared, so the answer is identical to the rebuilt index's while the per-request cost drops from re-tokenising every eligible unit (4.8 s for a 6,130-unit scope on the gem's own self-map) to the eligibility pass plus the search. `Retrieval::LexicalIndex#restricted_to(keys)` is the new public seam.
- Scoped vector search (`codebase_retrieve` with `packages:`/`source_paths:`) makes one native call to the in-memory vector store instead of one per hundred eligible ids: the adapter now declares its id-filter bound (`id_filter_batch_size`, nil for in-memory, 100 by default for adapters that bind every id), so a 5,990-id scope no longer costs 60 full buffer scans. The in-memory metadata store serialises each record's whole-record search haystack once instead of on every keyword search, dropping it when the record changes or goes away.
- The self-map (`woods:self_map`, `bin/woods-self-mcp`'s first launch) builds about a third faster. Its ~10,000 payload files were each written with their own `fsync`; they are now written without one and the payload tree is flushed once before the generation pointer moves, the same publish contract the app index already keeps. 17.4s → 11.5s on the gem's own checkout.
- Parse each Ruby file once per extraction run (#672). The PORO sweep and the source-reference pass both parsed every PORO unit file; they now share one run-scoped `SourceReferences::MemoCollector`, keyed by content digest, in full and incremental runs.
- An incremental cycle no longer spends one `git check-ignore` process per untracked or ignored configuration source building `skipped_files.json` (#721). `GitSourceFilter#skip_reasons` asks about every untracked source in one `git check-ignore --stdin -z` call and keeps the answers for the process until one of Git's inputs changes: the index, a `.gitignore` above a source, `info/exclude`, the Git configuration or the global excludes file it names (`GitIgnoreInputs`). A cycle over an unchanged tree now builds the report with no `git` process; after an index change it takes three (two `ls-files`, one `check-ignore`), whatever the number of sources. A fixture with 33 untracked or ignored sources went from 35 processes on every cycle to 0, or 3 after a `git add`. The report's content is unchanged. An edit to a file the configuration includes (`include.path`), or to a system configuration outside `/etc/gitconfig` without `GIT_CONFIG_SYSTEM`, is seen with the next index change.
- The dependency graph keeps its structural view (the graph without documentation units) until its structure changes.
  Writing the graph and analysing it each built their own view, so an application that indexes documents
  ranked the graph twice and serialized the view from scratch in every run that writes the graph.
  On a 10,389-node graph the write-then-analyse sequence goes from about 2.6 s to 2.1 s, with identical output.
- Make the unclaimed-Ruby sweep cheap on large applications (#672). A swept file whose only declarations are a class-family class (controller, mailer, component, job...) and its namespace wrappers is now recognized without parsing it: its class/module lines, in order, must spell exactly its governed constant (so any nested or sibling declaration still forces a parse), and that constant must be a family-owned class, so most controller and component files no longer cost a Prism parse. Class-family base classes are resolved once per run instead of once per class, and the owner fallback resolves a unit path with `realpath` only when the path crosses a symlink. On a 1,010-file fixture the PORO extractor fell from 1.05s to 0.44s with large controllers, and its cost no longer grows with their size.
- A model edit no longer re-runs the table, migration, database view and external consumer extractors unless the live table catalog differs from the published table units. A body-only edit, the common case, leaves all four alone. An ownership move re-runs the tables, migrations and database views; declared external consumers re-run only when the set of table identifiers changes. Schema dumps and migration files still re-run the whole family. Output is unchanged, and the incremental equivalence suite holds a model moved to another table and a model toggled abstract to a full extraction (#737).
- Every `_index.json` entry now names its unit `type` (#828), written from the same unit on the full and incremental paths, and `PublishedIndex#units` labels an entry of a shared type directory (`routes/`, `rails_source/`, `graphql/`) from it instead of opening the unit. Listing every unit of a ~10,000-unit index with ~3,700 routes drops from about 420 ms to about 40 ms. An index written before this change, or an entry naming a type its directory cannot hold, is still labelled by the guarded unit read.
- An incremental run decides whether a re-derived unit is unchanged before the method table, callback declaration sites and test examples are recorded, not after. Those three walk the unit's `source_code` with Prism and derive only from what the check compares, so a unit that comes out unchanged (most of a change's blast radius) skips them and keeps its published JSON byte for byte; the source line map, which depends on the file as it is now, is still recorded first. On a generated application with about 10,000 units, a one-file comment edit re-derives about 6,200 units, of which one is written: `register_and_write` dropped from about 1.35 s to about 0.94 s of a 9 s re-extraction phase, the remainder being the read and parse of each published unit for the comparison itself.
- The in-memory vector store now keeps each stored vector's norm and takes the query's once per search, so the cosine kernel is one multiply-add per dimension instead of three. Scores are bit-identical to before (both norms are accumulated in the same order the kernel used); a 12,000 x 768 search measured 1,126 ms to 574 ms per query, filtered and id-scoped searches halved alike.
- `woods:watch` start-up catch-up no longer re-extracts files whose modification time moved but whose content did not (#947). The modification time stays the first filter. Each candidate is then read once, bounded, and compared with the keyed digest every scope of the published `source_inputs.json` records for its path. A match drops the candidate, and the log says how many were dropped. Before, the comparison came from one whole-tree content scan. On a large application that scan could stop at its budget before it reached a candidate, so a reverted edit or a branch switch re-ran an extractor family wholesale and published nothing new. A path with no recorded digest, disagreeing digests, or bytes that cannot be read is still caught up.

### Security

- Redact credentials in published configuration source (#678).
  The source of `configuration` and `route_file` units passes four checks before it reaches the index: the credential
  scanner (known credential shapes, including URL-encoded and base64-wrapped ones), URL userinfo in any scheme with or
  without a password, private key blocks, and a string literal assigned to or passed after a credential-named key on the
  same line (`password: "..."`, `ENV["API_TOKEN"] = "..."`, `set :password, "..."`).
  Each match is replaced by a marker and the rest of the source is untouched.
  Redaction is best-effort: a credential with no recognizable shape under a name that says nothing is not detected.
  Boot, seed, deploy, root and route files must also resolve under the application root, so a symlink that leaves it is
  not read.
- Bound regex backtracking in `EventExtractor`. The built-in Wisper publisher
  pattern no longer lets two whitespace runs split the same spaces, which was
  quadratic on Rubies without the 3.2+ match cache. On Ruby 3.2+, configured
  `event_patterns` carry a 1-second per-match limit; a pattern that exceeds it
  is logged and skipped for that file while the other patterns still run.
- Guard untyped `IndexReader` unit and index reads against symlink escapes beyond the published payload directory,
  enforce `Rails.root` containment on legacy initializer/environment and rake file readers, and require `crass >= 1.0.8, < 2`.
- Keep template and dependency scans linear on adversarial source. The ERB
  form-action scan, the shared scanner's form-action, service, mailer, and job
  reference patterns, and the new HAML and jbuilder scans could backtrack
  polynomially; on Ruby 3.0 a crafted 50k-character file stalled extraction for
  seconds per pattern. Results are unchanged.
- Redact credentials in the source published for rake units. A `rake_task` unit's `source_code` (the whole rake file) and a `rake_support` unit's source now pass through the same guard as configuration sources: known credential shapes, URL userinfo, private keys, and literals assigned to credential-named keys are replaced with `[REDACTED]`. Parsing still reads the raw file, so task names, prerequisites and descriptions are unchanged.
- Make four backtracking patterns linear: the trace identifier split, the
  chunker's `do`-block detector, the query classifier's "rails ... work" and
  "solid queue ... recur" phrases, and the inlined-concern display block
  lookup. Before Ruby 3.2 a crafted identifier, source line, or retrieval
  query could hold a worker for seconds.

### Testing

- Run the ablation timed-executor descendant fixtures without the Bundler `RUBYOPT` the test process hands every child interpreter, and budget the two interpreter starts they need; the examples assert process cleanup, not startup speed, and no longer fail on a host where `bundler/setup` costs a quarter second per start.
- CI can run its full matrix on any branch on request (`workflow_dispatch`). A pull request skips the Ruby 3.0–3.2 and Rails 6.0–7.1 rows, so a change those rows guard can now be checked on its branch before merge instead of first failing on `main`.
- Add `script/ci-local`, which runs the lint, coverage-carrying unit and booted Rails 8.1 / 6.0 CI gates locally with per-gate timings, so extraction changes can be checked before a push. `--setup` installs the bundles.
- Bound concern callback/validation scans to whole identifiers, and keep the source-input fixture database and SQLite sidecars under its excluded temporary directory.
- Collect coverage in the Ruby 3.3 unit job instead of a second full suite run. Each parallel process stores its own SimpleCov resultset, and `script/parallel-rspec` merges them once and applies the unchanged 90% line floor. The SimpleCov settings now live in `spec/simplecov_profile.rb`. The `coverage` CI job stays as a thin check that fails when the unit jobs fail, so the release validator and maintenance rulesets keep their required check name.
- The incremental equivalence harness and the fixture boot scripts read
  Woods-written JSON through `Woods::AtomicFile.read`. A bare `File.read`
  tagged multibyte unit source US-ASCII under a POSIX locale and the
  comparison raised before it could report a difference.
- Make the MCP Inspector contract spec pass under host defaults: the server it spawns receives the bundler path Bundler resolved for the test process (the Inspector's redirected `HOME` hid a `~/.bundle/config` path), and captured Inspector output is read as UTF-8 whatever the host locale.
- Prove that an incremental run carries a library parent's change into its descendant's published payload before comparing it with a full run: a filter added to a base controller under `lib/` appears on its application subclass, and with the subclass's inheritance edge stubbed away the same run misses it. A pending library child publishes nothing of its parent, so its case asserts the blast-radius walk reaches it through the edge, with the same negative control.
- Report the local CI toolchain, effective dependency locks, source paths, and omitted hosted jobs before running gates. Capture representative hosted environments and support isolated, fail-closed toolchain matching without claiming a complete hosted replay.
- Make the watcher installation fixture select portable executable wrappers explicitly, so validation does not depend on user RubyGems configuration.
- `script/parallel-booted` runs booted spec files as separate rspec processes, several at a time: every `:booted_app` file keeps its own Rails process (the file sets that already shared one still do), the incremental-equivalence harness is split by its top-level groups into one line-filtered process per core plus one process per `WOODS_DIFF_SEEDS` seed, and each process gets its own `TMPDIR` and `TEST_ENV_NUMBER`. The children run with fewer, larger GC cycles (`WOODS_BOOTED_GC_TUNING=0` opts out), which the harness's slowest examples measured 4-10% faster. The `rails-matrix` CI job now runs its fifteen former serial single-process steps as two parallel steps, so the booted jobs that were the critical path of every run no longer leave three of four cores idle; locally the pull-request-depth harness went from 10m34s in one process to 2m36s in four. `script/parallel_rspec_timings.json` is regenerated from a current run (722 files; it listed 648), and `script/parallel-rspec --update-timings` reads its report as UTF-8 under any locale.
- `spec/ci/parallel_booted_spec.rb` checks the incremental-equivalence harness split with RSpec's own dry run: the line-filtered and per-seed processes together must declare every example of the file exactly once. A top-level loop with a second example, or a top-level form the line parser does not recognise, now fails that spec instead of silently dropping examples from CI.
- Run the CI unit suite as four parallel rspec processes through `script/parallel-rspec`, each with its own `TEST_ENV_NUMBER`, temporary directory, log and JSON report. Files are split by recorded timings in `script/parallel_rspec_timings.json`, and `--update-timings` rewrites that file from an rspec JSON report.
- Map the checkout once for the read-only `GemMapper` examples instead of once per example, cutting that spec file from about 58 seconds to about 20.
- Keep the real ENV object while isolating source-root overrides in relocated-root specs, avoiding a reproducible Ruby 3.0 CI crash.
- The Puma watch integration spec no longer times out intermittently under parallel CI. Puma 8 can wedge its own graceful shutdown when a stop or restart arrives as a signal, with no Woods code involved. The spec now triggers stop, restart and phased restart through Puma's control app, and bounds a stuck worker with `worker_shutdown_timeout`. Assertions are unchanged. (#883)
- Spec fixture repositories turn off git's background maintenance, auto gc
  and fsmonitor, and the release-state snapshot tolerates a lock file git
  removes mid-copy. `FileUtils.cp_r` of a fresh repository raced
  `.git/objects/maintenance.lock` into `Errno::ENOENT` in CI.
- Enforce the elapsed-time budgets of the complexity specs only when `WOODS_RUN_PERF_SPECS` is set, which the performance workflow does for every spec that includes `WallClockBudget`. Elsewhere the block still runs and an overrun is reported on stderr instead of failing, so shared runners and parallel processes no longer fail the unit jobs on timing noise.

## [2.1.0] - 2026-09-28

### Fixed

- Correct the generated development README banner after reopening a patch release: the next version is unreleased, while the existing stable gem remains installable with its released constraint (#555).
- Store app-owned event publisher/subscriber paths and ViewComponent sidecar paths relative to the application root, including event source annotations, so identical checkouts produce matching metadata and event source hashes while source reads and external paths retain their original locations.
- Restrict Phlex, ViewComponent and ActionCable discovery and direct extraction to application-owned runtime descendants. Dependency-only definitions and source-less framework classes are excluded consistently, and incremental reconciliation removes their stale units. Source containment now distinguishes sibling directories and treats dependency exclusions relative to the application root (#594).
- Resolve constant references to indexed library declarations on autoload-only paths when the exact registered constant and absolute source path match. Reference lookup still never executes autoloads or application methods; uncertain paths, namespaces, scopes, private access and typed collisions remain unresolved. Run a full extraction after upgrading to rebuild missing edges.
- Prefer an executable application bin/rake for the direct Console launcher, including a relative application directory; preserve explicit commands, remote defaults, and bundle exec rake fallback.
- Reject unsupported Console launcher configuration instead of silently ignoring it, count singular associations as zero or one through their guarded relation, and return a stable HTTP 503 after a Rails eager-load naming error until the application is fixed and restarted.
- Return zero for missing polymorphic association targets in Console association counts, and give a clear validation error for scoped polymorphic counts.
- Include metadata-only units in durable-store reconciliation, so deleting an empty-source unit removes its SQLite metadata under the existing mass-deletion safeguards.
- Keep embedding requests, stored vector widths, and cache identities consistent when restoring provider configuration or changing models, endpoints, or requested dimensions; refuse malformed or mismatched vectors before publication.
- Bound complete embedding inputs, including context prefixes, without silently truncating source. Known OpenAI models use a conservative UTF-8 byte-BPE bound; Ollama disables server truncation and reports strict refusals while local counts remain estimates. No tokenizer downloads occur during preparation. Oversized prefixes and unsplittable inputs fail with bounded unit diagnostics.
- Track preparation policy and ordered prepared-input fingerprints in embedding checkpoints so dependency, path, namespace and chunk changes invalidate stale vectors even when source hashes match. Old checkpoints require a one-time re-embed; completed durable batches remain resumable, and a changed unit is checkpointed only after its replacement and obsolete-chunk cleanup succeed. Unknown custom-adapter cleanup remains adapter-owned.
- Refuse incremental and targeted-refresh publication when a whole-app extractor raises before mutation or cannot initialize, even if sibling extractors succeed. The optional embedded `pipeline_extract` tool now reports failed full/incremental publication through its Tasks result instead of marking the task completed. Previous published generations remain active; retry the complete batch after fixing the cause. (#584)
- Reject changelog fragments without a leading list item before preparing a release, naming the invalid file and leaving the checkout unchanged.
- Index GraphQL schema classes, inherited resolver classes, and the runtime types of every application schema. Preserve distinct Ruby identities that share a GraphQL name, classify shared query roots consistently, and keep full, incremental, and targeted refresh results aligned when a schema changes a type's role. Failed schema introspection now reports the schema and preserves the prior published generation instead of publishing a partial inventory (#558, #562, #563).
- Report invalidly encoded HTTP origin settings with bounded startup diagnostics; preserve existing origin defaults and access checks.
- Use the same Console configuration error for malformed origins during automatic and manual middleware construction.
- Align HTTP preflight and SDK dispatch with one origin policy, normalize default ports, and reject malformed configured origins once at boot with a bounded diagnostic naming the entry. Explicit browser-origin allowlists replace loopback defaults.
- HTTP startup diagnostics consistently name `WOODS_MCP_HTTP_ALLOWED_ORIGINS` for malformed origins, including under a POSIX (`C`) locale.
- Accept uniquely proven runtime job and serializer source moves while preserving complete-discovery and duplicate-source checks. Collision errors now name a fresh full extraction as recovery after an unproven move.
- Refresh the complete job and serializer inventories after Ruby source changes so indirect runtime inputs, such as a job queue read from another constant, cannot leave incremental metadata stale. Non-Ruby batches retain graph-scoped selection. (#638)
- Resolve incremental Git changes relative to the Rails application in nested repositories, normalize and contain explicit changed paths before filtering, and ignore blank CI range variables while retaining failures for invalid revisions. Document exact-baseline cache restore and full extraction on CI cold starts (#571).
- Preserve nested runtime-discovered jobs and serializers by reconciling their complete file/runtime union; refresh BehavioralProfile through resolved Rails configuration. Fresh one-shot incremental tasks escalate schema and boot inputs to full extraction, while embedded incremental callers receive an actionable fresh-boot refusal. Disabling flow precomputation withdraws old flow documents and controller annotations atomically. These corrections are unreleased after 2.0.0. (#588)
- Reject conflicting source ownership during incremental extraction and targeted refresh before publication, matching the full-extraction collision policy. Preserve the preceding generation on refusal, retain same-file re-derivation and independent cross-type identities, and allow confirmed file moves or authoritative wholesale source replacement. Repair previously overwritten indexes with a successful full extraction after fixing the producer or declarations (#561).
- Preserve effective settings of injected built-in embedding providers through snapshot restoration and known wrappers; omit unsafe endpoint metadata and require explicit host configuration when a provider cannot be reconstructed safely.
- Preserve the declared identity of behaviorful inline modules in unmanaged library directories, restoring typed lookup and source-reference edges. Inline namespace-only wrappers retain distinct nested identities; mixin modules and empty namespace preludes keep their existing handling. Run a full extraction after upgrading to replace affected path-derived identities. (#639)
- Preserve application Bundler settings during agent preflight, accept Git checkout permission differences in watcher ownership, keep project-scoped agent receipts independent of user configuration directories, and document safe temporary plan paths on hosts with symlinked `/tmp`.
- Prefer an executable application `bin/rake` in `woods-extract`, retaining `bundle exec rake` as the fallback. Recognize installed Bundler Git gems as external source while keeping local overrides and explicitly scoped roots in application freshness coverage.
- Refuse incremental extraction and targeted refresh over legacy flat manifests or generations written by Woods 1.x before creating a payload. Full extraction remains the migration path, and generation indexes without writer provenance remain compatible with early v2 betas.
- Aggregate compatible reopened library declarations under their existing constant identity while retaining every source contributor, physical source boundaries, per-file Git/package facts and dependency edges. Full, incremental and refresh extraction reconcile the complete library family; incompatible owners still refuse publication. Run a full extraction once after upgrading to rebuild versioned source-reference evidence.
- Preserve nested class identities in one-line library namespaces, keeping namespace and class units distinct and restoring their source-reference edges. Read complete source when selecting module owners so heredoc text cannot become a declaration. Run a full extraction after upgrading to replace affected identifiers.
- Decode library contributors as UTF-8 independently of the process locale, retaining publication refusal and per-file diagnostics for invalid source bytes.
- Report local-preset vector reloads as degraded with an explicit MCP restart remedy. A running server no longer reports successful zero-vector refresh while retaining an older vector snapshot beside live SQLite metadata.
- Accept the GraphQL family alias for exact MCP lookup while returning the concrete published type, and normalize uppercase hexadecimal snapshot SHA inputs before detail and diff lookup.
- Preserve concrete search result types across scoped and unscoped family filters; support encoded slash-bearing unit resources; distinguish missing flow units and snapshots from valid empty answers; and report repeated malformed generation reads without exposing raw exceptions or falling back to unrelated payloads.
- Honor the owning Rails `main` or `once` autoloader when naming declared source constants, preserving loader-specific inflections, namespaces, collapses, ignored paths and copied-root ambiguity. This prevents once-autoloaded library children from colliding under their shared wrapper identifier. Rebuild affected indexes with one full extraction after upgrading. (#579)
- Publish a usable code index when freshness evidence alone exceeds its size limit, with bounded `unavailable` status, stable `source_manifest_too_large` reason, measured bytes and limit. Preserve verified source-reference reuse for incremental work, keep watcher catch-up bounded, and avoid recommending an identical full rebuild in status or hooks; corrupt evidence, failed writes and unstable source retain their safeguards.
- Preserve source-consumption evidence for successfully extracted models when another model fails, so an optional framework model with a missing table does not prevent unrelated incremental extraction or refresh. The failed extractor remains explicitly unverified; failed models and changed retained source are not certified (#568).
- Accept incremental source-ownership moves out of surviving files when completed discovery proves a unique replacement. Collect changed-file candidates before registration and pruning so file order cannot decide acceptance, while preserving collision and incomplete-loading safeguards (#574).
- Read typed and bulk published units as UTF-8 regardless of the process locale, restoring typed lookup, scoped search, exports, and lexical MCP startup for indexes with non-ASCII identifiers or source (#570). Reject malformed UTF-8 without replacing source bytes.
- Block Bundler source-control publication tasks, reject nested changelog entries before preparation, include published-index checks in surface inventory, validate release text as UTF-8 under any locale, and correct transition/recovery guidance. No release transition or publication occurs as part of these fixes.
- Preserve every repeated method definition when chunking singleton class bodies, nested classes, and inlined overrides. Later definitions receive deterministic occurrence suffixes instead of overwriting earlier source.
- Restore ordinary Ruby `Resolvers::Base` subclasses omitted by runtime GraphQL discovery. Verify loaded ancestry and preserve their historical `graphql_type` identities during full extraction, incremental updates, and refresh. Run a full extraction to recover helpers missing from an earlier 2.1 development index.
- Preserve schedules with the same task name across Solid Queue, Sidekiq-Cron and Whenever. Only conflicting identifiers gain a deterministic format qualifier; unique identifiers stay unchanged. Full, incremental, refresh and file extraction use the same allocation. Ambiguous task keys within one format fail before publication instead of overwriting a schedule (#594).
- Verify source inputs through stable directory symlinks under their logical application paths, so unrelated static-assets links no longer prevent first publication. Retain distinct aliases, exclude output aliases, bound cycle traversal and refuse changing links or scoped external files before reading their contents. Run a fresh full extraction after upgrading to establish the updated source-capture rules (#653).
- Encode Unblocked branch citations, retain separate repository/ref ownership scopes, and provide resumable explicit URI migration with a no-write preview. Refuse foreign-collection URI overwrites and incomplete pagination; preserve unknown remote documents and report incomplete cleanup. The upgraded manifest is version 2; keep a backup and one writer per local manifest and remote scope.
- Avoid reading every GraphQL and framework unit during unscoped identifier searches; use published summary types and resolve legacy types only when needed. Searches retain readable matches and report partial coverage when an individual candidate unit is unreadable or corrupt.
- Use owned runtime ancestry for manager and Pundit classification, select actual migration declarations without executing historical files, and retain distinct class/instance method chunks with punctuation and operator names. Migration helper siblings no longer supply identity or DDL metadata; ambiguous declarations are reported and duplicate identities retain the publication collision guard.
- Keep source-freshness evidence bounded and scoped to the checked checkout: enforce the 16 MiB reader limit for source evidence and launcher handoffs, distinguish installed gems from uncaptured application source, retain accessible scan results after entry errors, and avoid invented additions/deletions from missing or incomplete baselines. Status exposes root provenance and separate deep-check versus fresh-capture advice; copied-index task checks default to the invoking application directory.
- Remove vanished SQLite metadata during full and incremental embedding with dump-backed vectors, including source-empty and typed records, while retaining incremental purge guards. Restore vector type filters from the same SQLite metadata store used by standalone retrieval (#572).
- Extract default-attribute and parenthesized `state_machines` declarations, including multiline arguments, without changing named-machine identifiers. Keep each declaration's states, events and initial state within its own block; do not execute callbacks or infer dynamic attribute names.
- Skip Unblocked inventory documents without a usable URI. Report incomplete synchronization with a migration or manual-cleanup remedy when legacy ownership remains unresolved, including stale legacy receipts; URI prefixes alone never authorize deleting another ref's documents.
- Name bounded, escaped paths and verification reasons when source-reference publication refuses undecodable filenames, while keeping the preceding generation active.
- Handle undecodable filenames without crashing source capture or polling: keep source evidence incomplete, bound escaped diagnostics, and retain the previous generation when reference verification fails. Preserve valid UTF-8 paths under the C locale.
- Preserve Unicode roots, output directories and edit paths through Ruby-only refresh and SessionStart hooks under the C locale. Keep failed batches queued and sanitize malformed JSON/encoding diagnostics (#592).
- Add explicit token-checked recovery for abandoned managed watcher claims protected by lifetime filesystem leases, preserving live owners and permanent coordination files during cleanup. Treat blank idle timeouts consistently, resolve boot-free check defaults beside the selected Rakefile, refuse implicit verified-launch output mismatches before publication, and report safe, actionable identity-key diagnostics.
- Catch source edits made between extraction capture and publication when watch starts, including the interval after final verification and whole-second file timestamps. Compare candidate content with the published source identities to avoid repeating unchanged work, and reconcile older indexes without capture metadata once before using the new boundary (#585).
- Keep deletion-only watcher startup reconciliation queued after extraction, lock, or publication failures, including when no source paths can safely be named (#640). Check publication errors before accepting empty-touch incremental runs, so failed withdrawal of disabled flow artifacts reports degraded status and retries the original event (#641).
- Preserve the canonical identities of loaded Struct/Data classes assigned inside class or module wrappers under `app/models` and `lib`, instead of omitting them or colliding on the wrapper name. Verified assigned classes also participate as source-reference targets; constructor block bodies remain outside reference coverage. Run a full extraction after upgrading to repair earlier identities and rebuild the version 3 source-reference cache; older caches refuse incremental publication (#559).

### Added

- Discover all application-owned `ActionMailer::Base` descendants, including `ApplicationMailer`, direct framework subclasses and application subclasses of external mailer bases. Their defaults, layouts, callbacks and actions remain reflective: extraction does not deliver mail or invoke callback/default procs (#594).
- Add internal constant-reference collection and conservative resolution foundations for PORO and library dependency coverage (#475). The integrated pass described below adds these verified references to the published graph.
- Add conservative method-body constant references from models, controllers, services, POROs, library units and concerns to verified indexed targets (#475). Publish forward/reverse relationships and cached unresolved candidates atomically; incremental extraction and refresh update unchanged callers when targets appear or disappear. Supporting writers require a full extraction to establish a reference-cache baseline when upgrading older indexes. They refuse publication if captured source changes during boot/extraction or a scoped refresh leaves changed reference-bearing Ruby units unprocessed, retaining the preceding generation. Dynamic or ambiguous references remain outside the declared coverage.
- Discover callable standalone modules under `app/models` as `poro` units with `ruby_kind: module` metadata, using verified runtime and source ownership. Namespace-only wrappers and uncertain owners remain excluded; runtime model mixins retain concern ownership. Run a full extraction after upgrading to populate these units and their source references (#552).
- Add `release:retarget` for moving an untagged alpha to the next minor development line, preserving changelog entries and refusing dirty or previously tagged version lines.

### Build

- Add an exact-candidate 1.6.4 maintenance release profile and select the legacy package SDK floor through trusted release metadata, preserving published 1.6.3 and normal v2 controls.
- Add a 2.0.1 maintenance release profile bound to its exact branch and 2.0.0 base, retaining normal v2 CI and package tests and revalidating every maintenance profile after release approval.

### Documentation

- Mark included capabilities as Woods 2.1 in the public guides, align the upgrade baseline with reference-cache format 3, and link the published Console security advisory. Plugin availability checks remain independent of release preparation.

- Clarify v1-to-v2 configuration changes, snapshot preservation across cleaning, retained runtime freshness evidence, early middleware setup, structural readiness and custom-process MCP capabilities. These notes describe existing behavior; they do not add tools or restore unsafe eval.
- Clarify supported Console redaction, SQL projection, adapter timeout and HTTP origin behavior, including maintenance-line differences.
- Update plugin setup, MCP configuration, and diagnosis guidance for Woods 2.0.1 and the 1.6.4 maintenance patch, with version-specific Console compatibility links and separate checks for unreleased 2.1 capabilities.
- Clarify search completeness, GraphQL lookup aliases, local MCP reload limits, explicit Unblocked legacy-ref migration, extraction launcher selection, and legacy index write guards in public guides and agent skills. Explain usable code indexes with oversized source evidence and the `inspect_source_limits` remedy without promising freshness or recommending repeated identical rebuilds.
- Pin the reviewed 1.6.4 and 2.0.1 maintenance candidates after complete protected-branch CI; retain exact-artifact, fresh tag CI, and protected publication gates.

### Performance

- Scope incremental job and serializer reconciliation to relevant paths, affected units and newly nested runtime classes. Identical registered unit bytes no longer enter touched, Git-enrichment or dependents-update sets.

### Security

The Console protections below include the fixes already published in Woods 2.0.1 and 1.6.4; see [GHSA-wxxx-6hqc-qm8g](https://github.com/lost-in-the/woods/security/advisories/GHSA-wxxx-6hqc-qm8g).

- Refuse unsupported PostgreSQL escaped identifiers in raw Console SQL before query execution. Ordinary quoted identifiers, literal contents, and comments retain their existing behavior.
- Share validated Console query projections between execution and typed EAV redaction context, including whitespace normalization.
- Strengthen Console SQL result provenance and protected query-input checks across supported database families. Preserve EAV redaction for typed keys and keep independent table patterns compatible.
- Apply and restore the supported MariaDB statement timeout through MySQL-family adapters.
- Refuse SQL relation and CTE column alias lists while output redaction is configured, with an explicit redaction-identity error before execution. Direct unaliased projections remain supported.
- Tighten Console SQL policy, adapter compatibility, and whole-row and multi-source redaction while retaining supported structured reads. See the repository security advisories for release details.
- Strengthen per-mount Console transport guards and protected-value rendering. See the repository security advisories for release details.
- Apply typed key/value redaction consistently to case-variant and schema-qualified source table names, retaining all matching model types when source schemas are ambiguous.
- Strengthen retrieval context isolation and reload behavior on shared cache stores. See the repository security advisories for release details.

### Testing

- Extend the POSIX-locale CI lane to extractor, embedding and plugin regressions, and isolate update-check specs from the caller's `WOODS_NO_UPDATE_CHECK` setting.

## [2.0.0] - 2026-09-23

### Added

- **`WOODS_GIT_DIR` selects a Git directory and its HEAD explicitly.** It wins over
  whatever repository Woods would otherwise find, at all three of Woods's git
  call sites: per-unit enrichment, `manifest.json` provenance, and the
  `woods:incremental` diff range. All three build their command line with the
  new `Woods::GitCommand.argv`. For a container with a relocated complete Git
  layout, select the linked worktree's `worktrees/<id>` directory, deriving
  the ID from Git metadata. Selecting the shared root instead selects the
  primary checkout's HEAD. A same-path mount needs no override.
- **Database-partition layer for multi-database apps (#280).** Model units record
  `metadata[:database]` from `connection_db_config` (Rails 6.1+, `nil` on 6.0), so a model
  that inherits `connects_to` from an abstract class reports the inherited database.
  Association entries carry `from_db`, `to_db`, `through_db` (the has_many :through join
  model's database, nil for a plain association), and `disable_joins`; `metadata[:foreign_keys]`
  lists each foreign key's `from_table`, `to_table`, and `column` (the target table's owning
  database is a graph-level lookup, not stored per model). The dependency graph gains additive
  node keys (`database`, `table`, `foreign_key_tables`) and edge keys (`through`, `through_db`,
  `disable_joins`); a graph with none of these serializes exactly as before.
- **`cross_database_edges` report.** `GraphAnalyzer#analyze` lists association and
  foreign-key edges that cross databases, with `kind` set to `join_through_across_databases`
  when `disable_joins` is false and `from_db`, `through_db`, or `to_db` disagree (a nil
  `through_db` falls back to comparing the two ends). A foreign key never resolves to an
  owner living in its own source database, even when another database also claims the
  table; only when every owner sits elsewhere, across more than one database, does the
  entry come back with `to: nil` and an `ambiguous_owners` list instead of guessing.
  Written to `graph_analysis.json`; exposed through `graph_analysis` in Task 10.
- **A phase breakdown of one full extraction of the fixture app**, in
  `docs/WATCH_DAEMON.md`. Graph analysis, PageRank included, is 3.2% of the run;
  git enrichment is 11.6%; the one phase over 15% is `RailsSourceExtractor`,
  which is 52.6% only because 119 of the fixture's 147 units are framework
  sources.
- **Positioning against Rubydex, rails-mcp-server, and ruby-lsp-rails.** `docs/WHY_WOODS.md`
  gains a comparison table with versions checked on 2026-09-08, and frames Rubydex as
  complementary on symbol references.
- **Git commit facts land on graph nodes before analysis (#280).** Both extraction
  paths copy `commit_count` and `change_frequency` from a unit's git metadata onto its
  graph node: full extraction after git enrichment and before graph analysis
  (`Extractor#annotate_graph_with_git_data`), incremental extraction as part of the
  per-unit JSON patch (`Extractor#annotate_node_from_git`). A patch missing one of the
  two keys leaves the node's existing value for that key alone rather than clearing it.

  This gives `GraphAnalyzer` access to git facts without holding every unit in memory,
  which an incremental run never does.
- **`volatile_dependencies` report (#280).** Git churn and graph edges finally meet:
  `GraphAnalyzer#analyze` lists edges whose dependency has at least
  `config.volatile_dependency_ratio` (default `3.0`) times the dependent's commit count,
  ranked by the dependency's PageRank. Young classes (fewer than 5 commits, or `new`)
  are skipped, and the report is informational only. The top 20 are persisted in
  `graph_analysis.json` (`stats.volatile_dependency_count` reports the full qualifying
  total); the top 5 appear in `SUMMARY.md`. Each entry carries both ends' node types
  (`from_type`/`to_type`). PageRank now runs inside `analyze`.
- **`Woods::PublishedIndex` (#280).** A small read-only Ruby API over one published index
  generation for RuboCop cops and gate scripts: look up units by identifier (optionally
  scoped to a type, to avoid a same-identifier collision across type directories), iterate
  edges with their attributes, build a table-to-database map, pin a retained `payloads/gen-N`
  under the same retention lock protocol as `PayloadStore#prune`, and get a checksum keyed to
  the pinned payload for `external_dependency_checksum`. Raises
  `Woods::PublishedIndex::CorruptPointerError` for a `generation.json` that exists but will
  not parse, rather than reporting zero published generations. `docs/PUBLISHED_INDEX.md`
  includes a worked `Multidb/ForeignKeyAcrossDatabases` cop.
- **Agent-level ablation harness (#280).** `woods:evaluate:ablation[task_set]` runs a task
  set twice per task, with the index on and off, through any agent command that prints
  `claude -p --output-format json` style output. Each trial runs in a disposable git
  worktree checked out from a fixed baseline SHA, verifies Woods availability before
  running, and enforces a per-trial timeout. Reports resolution rate, tokens, cost, turns,
  and errors per condition with the delta, plus provenance (agent command, model, MCP
  config, Woods generation, baseline SHA) per result. No Rails boot. This is a harness for
  collecting paired runs, not causal evidence. `docs/EVALUATION.md` now documents
  `woods:evaluate`, the baseline, and the ablation in one place.
- **Plugin hooks for index freshness (#280).** The Claude Code plugin (2.3.0) ships two
  opt-in hooks under `plugin/hooks/`: a `PostToolUse` hook that runs `woods:incremental`
  in the background when an edit touches models, routes, migrations, schema, or a
  `package.yml`, reading `cwd` from the hook payload so linked worktrees refresh their own
  index; and a `SessionStart` hook that warns when the published generation predates the
  last commit (scoped to commit timestamps, so it does not cover uncommitted edits or an
  older checkout). Both do nothing until `WOODS_HOOKS_ENABLED=1` is set, honor
  `WOODS_HOOKS_DISABLED=1`, and resolve the index directory the same no-boot way
  `woods:watch_status` does (`WOODS_OUTPUT`, default `tmp/woods`). Lock contention batches
  concurrent edits instead of dropping them: a busy hook appends its path to
  `hook-pending.txt` and returns, and the lock holder drains it in a loop until empty
  (mkdir-based lock on hosts without `flock`, reclaimed after `WOODS_HOOK_LOCK_STALE_SECONDS`,
  default 1800, when a crashed run leaves it behind). Docs gain the Rails 8.1 `config/ci.rb` step
  `step "Woods: refresh", "bin/rails woods:incremental"`.
- **Packwerk package layer (#280).** A new `package` unit type reads every `package.yml`
  `enforce_dependencies`, `layer`, `public_path`, `owner`, with a `package_dependency`
  edge per declared dependency. Any `package.yml` change re-runs the extractor wholesale
  during incremental extraction. Woods reports boundaries; `pks check` and
  `packwerk check` keep enforcement. A pack-resident file-based unit (a service under
  `packs/billing/app/services/`) is still not discovered by `PathDispatcher`, so it never
  becomes a unit at all (follow-up B-175).
- **Package membership on units (#280).** Every discovered app-owned unit under a package
  root carries `metadata[:package]` and its graph node carries `package`, on full and
  incremental runs alike; a `package.yml` change re-annotates the affected units in the
  same incremental run.
- **`undeclared_package_edges` report.** `GraphAnalyzer#analyze` lists every edge that
  crosses a package boundary the source package never declared, read from the `package`
  node attribute and each package unit's own `package_dependency` edges. `dependents`,
  `lookup`, and `domain_clusters` already show the units; this shows the boundary an
  agent is about to cross. Enforcement stays with `packwerk check` / `pks check`.
- **`graph_analysis` exposes the cross-database and volatile-dependency reports.**
  `analysis` accepts `cross_database_edges`, `volatile_dependencies`, and
  `undeclared_package_edges`; `all` paginates them like every other section, and the
  markdown and plain renderers print edge-shaped items on one line each.
- **`woods:check:moved_messages` (#280).** Compares two retained payload generations through
  `Woods::PublishedIndex` and lists every public method name that looks like it moved between
  units while its `test_coverage` edge did not follow. Each row is a candidate move into a unit
  without mapped tests, not a proven coverage loss. `WOODS_CHECK_STRICT=1` exits 1 for CI. No
  Rails boot.

- **MCP 2026-07-28 support** (B-111–B-114). The gemspec now requires `mcp >= 1.2, < 2.0`,
  the release that added the 2026-07-28 protocol revision.
  - **Stateless Streamable HTTP by default.** `woods-mcp-http` no longer mints
    `Mcp-Session-Id`, so restarting it (gem upgrade, machine sleep, worktree rebuild) is
    invisible to connected clients instead of invalidating every session, and several
    instances can serve one volume-mounted index without sticky routing. Set
    `WOODS_MCP_HTTP_STATELESS=0` for a client that still needs sessions, the GET SSE
    stream, or DELETE teardown — a transitional escape hatch, since all three are gone
    from the specification.
  - **Tasks extension** (`io.modelcontextprotocol/tasks`). `pipeline_extract` and
    `pipeline_embed` return a durable task handle to clients that declare the extension:
    poll with `tasks/get`. Cancellation is not advertised: `tasks/cancel` returns
    `Method not found` because Woods cannot safely stop work already holding the
    pipeline lock or prevent it from publishing. Records live on disk under
    `<index_dir>/tasks/`, so a run reports real success or failure, a client that drops
    mid-run can reconnect — even to a restarted server — and collect the result, and a
    task whose owning process died resolves to `failed` instead of leaving an agent
    polling forever. Clients that do not declare the extension get the previous
    fire-and-forget behaviour, unchanged.
  - **Cache hints and deterministic tool ordering.** List and read results carry
    `ttlMs` (default 10s, `WOODS_MCP_CACHE_TTL_MS`) and `cacheScope: "private"`, and tools
    are advertised in sorted order so a host with optional integrations wired presents the
    same tool block as one without.
  - **`server/discover`** is answered, advertising supported versions, capabilities and
    the Tasks extension.

- **`embedding_provider = :fake`** — the deterministic bag-of-words provider is now a
  first-class citizen (promoted from spec support), and `Builder` also accepts an injected
  provider object responding to `#embed`/`#embed_batch`. `woods:embed` → `woods:retrieve`
  now runs fully offline; `woods:retrieve` resolves all four backends through the
  configuration instead of hardcoding Ollama + in-memory stores (#178).
- **Notion sync manifest** — unchanged pages cost zero API calls on re-sync; changed pages
  update by cached page id without a title query; `WOODS_NOTION_FORCE=1` bypasses for one
  run (#207).
- **`woods:validate`** warns for units whose `file_path` resolves neither as written nor
  under `Rails.root` (#169).

- **`rake woods:watch` — a resident extraction daemon** (#164, phase 2). Watches the app and
  keeps the index current as files change, instead of as-fresh-as-the-last-explicit-run. One
  cycle is watch → debounce → classify → reload if needed → extract → publish. Freshness was
  pull-based because every sync from a cold process pays a full Rails boot; a process that
  stays booted removes that tax without giving up runtime-true extraction. Development only —
  it adds no network listener. See `docs/WATCH_DAEMON.md`.
  - **Restart triggers, Spring-style.** A change to `Gemfile.lock`, `config/**`, or the schema
    stops the daemon with a degraded status and exit `75` for a supervisor, because Rails'
    reloader re-runs none of it.
  - **Failure posture.** A failed reload (the mid-edit syntax error) publishes a degraded
    status naming the reason and leaves the index intact at its last good generation. The
    daemon never crash-loops, never publishes a partial write, and never advances the
    generation over work that didn't land.
  - **Storm handling.** Above a changed-file threshold (default 50) a branch switch falls back
    to one full extraction rather than N incremental steps.
  - **Two watcher backends.** The `listen` gem when the host has it; a dependency-free polling
    scan otherwise — which is also the right choice inside a container, where native FS events
    don't cross bind mounts reliably.
- **Multi-instance operation across worktrees** (#164, phase 4). Worktrees stay disjoint by
  construction (own `Rails.root`, own `tmp/woods`), so the work is within one worktree: the
  daemon, a manual `woods:extract`, and a hook-triggered `woods:incremental` now share the
  existing `PipelineLock`. The daemon yields to another writer and carries its paths into the
  next cycle rather than losing them; manual runs wait up to 30 s and then proceed with a
  warning rather than hanging a terminal; and `woods:incremental` skips entirely when a live
  daemon is already watching the tree (`WOODS_IGNORE_WATCH=1` overrides). New
  `rake woods:watch_status` exits 0 when a daemon is alive, so a worktree hook can revive one
  without parsing anything. `Woods::Watch::Daemon`'s `idle_timeout` (off by default) stops a
  daemon in a dormant slot so it stops holding a booted app's memory.
- **An MCP freshness contract** (#164, phase 3). `woods_status` now reports the index
  `generation` (number, when it moved, what moved it), whether the **working tree** is dirty
  plus a fingerprint of it, and the watch daemon's state (`running` / `degraded` + reason /
  `stopped` / `absent`). `git_sha_matches_head` only ever saw *committed* HEAD, so an agent
  forty uncommitted edits deep was told the index matched while every answer described the
  tree before those edits.
- **`IndexReader` self-refreshes on a generation change**, making the MCP `reload` tool an
  optimization rather than a correctness requirement. A long-lived server used to hold
  whatever it read at boot, so an agent working alongside a running extraction silently got
  answers describing the tree as of the last server start. The check costs one `File.stat` of
  a ~100-byte file per read. `IndexReader#with_pinned_generation` extends it across a sequence
  of reads. Indexes with no generation file behave exactly as before.
- **`Woods::Generation`** — a monotonic marker for "which version of the index is on disk",
  written atomically as the last step of a successful run by *every* extraction mode (full,
  incremental, targeted refresh, daemon cycle). Never advanced by a run that failed or changed
  nothing, so staleness stays honest.
- **`Extractor#refresh(*keys)` and `rake "woods:refresh[routes]"`** (#164, phase 1). Re-runs
  named extractors wholesale against an already-booted app, replacing every unit of the types
  they own. The unit types with no per-file entry point — routes, middleware, engines,
  scheduled jobs, state machines, factories, events, database views — were only reachable by
  full extraction from a cold boot, which was an artifact of the boot cost rather than
  anything inherent: in a booted process re-running one extractor takes seconds. A routes
  refresh cascades to the extractors that embed the route table. Any extractor key is
  accepted, so `refresh(:models)` is a legitimate way to re-derive models after a schema
  change.
- **`Woods::ReloadPolicy`** — the reload-trigger inventory (#164). Classifies a changed path
  as `:ignore`, `:reextract` (Woods reads bytes; no Rails involvement), `:reload` (an
  autoloaded constant changed) or `:restart` (boot-captured state changed — initializers,
  `config/**`, `Gemfile.lock`, schema). Consumed by `Watch::Daemon` on every cycle, and
  tested against the `railties >= 6.0` support matrix. `spec/reload_policy_spec.rb` derives
  its samples from the `PathDispatcher` rules themselves, so the two cannot drift apart
  silently.
- **Differential test harness for incremental extraction**
  (`spec/integration/incremental_equivalence_spec.rb`, tagged `:booted_app`). Applies
  randomized create/modify/delete/rename sequences to a booted fixture app and asserts, at
  every step, that the incrementally-maintained index matches a cold full extraction: same
  units, same unit content, same graph, PageRank recomputed. Tune with `WOODS_DIFF_OPS` and
  `WOODS_DIFF_SEEDS`; runs in CI on every Rails-matrix row.
- `Woods::ChangeSet` — one normalization of "what changed" (absolutize, de-duplicate, split
  present from vanished) shared by every entry point, so the git-diff caller and the watch
  daemon can't drift apart.
- **`release:prepare` runs a live preflight before printing the tag and dispatch
  commands.** The new `release:preflight` task (also runnable standalone) checks, via
  `gh api`, that the live `release` environment still requires review and disallows admin
  bypass; that `REQUIRED_CI_JOBS` in `script/validate-release-run` still matches
  `ci.yml`'s job names; and that both `release.yml` download-artifact steps set
  `merge-multiple: true`. Every check is advisory: a missing or failing `gh` skips with a
  note rather than blocking prepare. CONTRIBUTING.md and the release-flow skill also gained
  a "when a dispatch fails" guide (which failures a main merge alone fixes versus which need
  the tag moved, and only before publication) and the documented final step for creating the
  GitHub Release entry by hand, which the workflow deliberately never automates.
- **A release_v2 spec greps `spec/` for hard-coded current-version literals** (`'= 2.0.0'`,
  `"2.0.0\n"`, `gem_version: '2.0.0'`-shaped strings), built from `Woods::VERSION`'s base, so
  the next version bump cannot leave one behind the way the beta1 cut did.
- **`WOODS_PROFILE=1` logs a timing line per extraction phase.** The per-extractor
  lines already reported extraction itself; everything after it (payload seed, previous
  graph load, eager load, blast radius, re-extraction, type index, graph analysis, flows,
  manifest and summary, publish) was unattributed, so a slow run could only be split by
  guessing. One `[Woods] [profile] <phase> in N.NNs` line per phase, on the monotonic
  clock. Off by default and free when off.
- **`durable_payload_writes` restores the per-file `fsync` on payload files.** Boolean,
  default `false`. Off is not the weaker setting: readers resolve only through
  `generation.json`, and every publish now flushes the whole payload before writing that
  pointer, so the contract holds either way. Turning the key on buys exactly one thing, an
  individual payload file being durable before the pointer exists, and pays two forced
  flushes per file (about 8.9ms each on btrfs) for it. It cannot disable the publish
  flush, which has no opt-out.

- **`incremental_blast_radius_depth` bounds how far an incremental run re-extracts.**
  `extract_changed` walked the unbounded transitive dependent closure of every changed
  file, so one edit to a widely referenced unit re-extracted most of the app. The new key
  caps the walk at N reverse hops (`nil`, the default, keeps the unbounded closure). A
  unit outside the cap keeps its content and still gets its `dependents` list refreshed by
  the run's second pass, which the equivalence harness now covers under a cap of 1. The
  default stays unbounded on purpose: an STI grandchild inherits its grandparent's
  associations, validations and callback chain while sitting two hops away in the graph,
  and nested `has_many :through` resolves the same way, so a host opts in for a tree it
  knows has neither. On a 200-service chain in the dummy app, one leaf edit re-extracts
  200 units unbounded and 2 under a depth of 1.
- Optional `changelog/<type>_<slug>.md` entry files let parallel branches record changes without editing the same Unreleased block. `release:prepare` validates, folds, and removes consumed entries; release validation refuses leftover entries at the tagged SHA (B-179).
- Add optional `volatile_dependency_limit_per_target` to keep one hot dependency
  from filling the volatility report (B-188). Apply the per-target edge cap before
  the global top 20, preserve the default output, and expose the configured cap
  and reported count alongside the full qualifying count when enabled.

- Gate retrieval quality in CI with a versioned Canopy runtime corpus, captured
  real MiniLM vectors, per-strategy quality floors, latency observations, and
  exact output-token counts. Preserve known failed queries in the evidence (#227).
- Bound `dependencies` and `dependents` traversal work independently of response
  pagination, with configurable node/edge budgets and explicit partial-result
  reasons. Filtered edges and reverse relationship checks consume the edge
  budget; complete small results retain their existing shape (#311).

- Document the published filesystem layout for non-Ruby consumers, with pinned
  Bash/jq and Python reads, retention-race handling, and structural snapshot
  publication guidance (#306).

- `WOODS_WATCH_TRUST_FOREIGN_HOST=1` lets watch status, incremental/clean guards,
  daemon startup checks, and MCP trust fresh foreign-container heartbeats without
  checking an unrelated local pid. This is opt-in; foreign records expire after
  15 minutes, and malformed or excessively future timestamps are rejected (#321).

- `WOODS_WATCH_POLL_INTERVAL` configures positive, finite seconds between watch
  polling scans, including fallback from native watching (default 1.0; #322).

- Published manifests record `woods_version`, the last publisher's gem version,
  for Rails extraction and static self-maps. MCP exposes it independently of the
  reader version, and `woods:validate` gives nonfatal warnings for malformed
  writer versions or different major versions. Older manifests remain valid
  without this optional provenance field (#323).
- Supply concise, capability-aware Index MCP instructions through initialization and modern discovery, with status-first retrieval guidance, bounded traversal and source verification. Preserve the SDK's omission for protocol `2024-11-05`; tool registration and authorization remain unchanged. (#402)
- Added generation-bound source-input evidence with bounded `current` / `drifted` / `unknown` status, per-consumer incremental provenance, private keyed content identities, and a fresh-process `woods-extract` launcher. The opt-in session hook now checks source content through the shared no-environment status task. Old indexes and unproved boot/runtime consumption remain explicitly unknown.
Add separately opt-in, bounded Claude orientation and post-edit candidate context from a retained published generation, with explicit uncertainty, repeat suppression, independent refresh controls, and an installed `woods-hook-context` helper.
Explicit Claude and OpenCode edit adapters preserve every affected patch path,
including both rename sides, through the shared durable refresh queue. Native
OpenCode registration is optional and version-pinned; unsupported or escaping
events produce diagnostics without claiming refresh.
MCP `search` now reports whether its returned matches exhaust the requested domain, prove an additional match, or leave the remainder unknown after a scan budget or regex timeout. Bounded lookahead shares the existing scan budget, deep reads preserve typed identities, and detected artifact corruption remains an error. JSON and text formats distinguish returned counts from exact totals; agent guidance explains how to narrow partial searches. Mixed Rails/gem source directories remain searchable and loadable by lexical retrieval while rejecting unrelated type mismatches.
`woods:validate` now checks semantic graph invariants against typed unit indexes and artifacts within one pinned published generation. It detects broken reverse membership, invalid sources, duplicate typed variants, file/type index drift, and missing indexed nodes while accepting cycles, unresolved targets, legacy string edges, and the Woods static source map. Validation remains read-only, preserves existing report/exit behavior, and reports actionable identities without repairing the graph.

The validator, deep search, and lexical retrieval accept all four GraphQL unit types in the shared `graphql/` directory, preserving actual typed identities and existing directory-family search labels.
`dependencies` and `dependents` accept optional `explain: true` to retain typed source ownership, original edge direction and relationship attributes, and bounded shortest witnesses. Explanations distinguish direct records from transitive reachability, preserve unknown labels and ambiguous target candidates, and retain ancestor context across pages. Existing compact responses remain unchanged; explanation work shares traversal budgets.
Publish additive `reverse_via` target buckets with typed source identities, relationship labels and association attributes, preserving existing `reverse` arrays and legacy graph loading.
- Mark whole-file caching, configuration, test mapping, Rails source, and gem source graph nodes and typed variants with `kind: "file_profile"`, preserving file membership and identifiers while letting consumers distinguish profiles from constant-owned units (#417).
Add `woods-agent-config` for explicit Claude Code project/user setup, update, and removal. Preview saves one private edit plan; apply checks its original snapshots, preserves unrelated configuration, tracks owned entries and instruction sections, and supports recovery after interrupted writes. Host/Compose preflight checks the installed Index Server and published index.
- Add opt-in compact source evidence and declared API outlines to retrieval and lookup, with complete published spans, explicit omissions, honest generation/source provenance, and typed SHA-guarded full-source follow-up. Existing full-source behavior remains the default.
- Add explicit embedding-free lexical retrieval over published extraction units. Set `WOODS_RETRIEVAL_MODE=lexical` for Index MCP or `config.retrieval_mode = :lexical` for Ruby builders; field-aware ranked results preserve typed identity, generation consistency and budgeted matching evidence without provider or vector access. Semantic retrieval remains the default.
- Add explicit package and application-relative source-path scopes to ranked retrieval and discovery, with eligibility before candidate limits, typed scope metadata, and native scoped vector searches without re-embedding.
- Add managed development watcher startup with fresh-process restart handling,
  explicit Foreman/external/Puma installation modes, portable owned configuration,
  preview/update/removal/recovery, and separate supervision diagnostics. Keep raw
  `woods:watch` supervision compatible. See [#538](https://github.com/lost-in-the/woods/issues/538).

### Performance

- **Controller and mailer chunk extraction parses each file once, not once per
  action (P1).** `AstSourceExtraction#extract_action_source` re-read and re-parsed
  the defining file for every action, so a 30-action controller cost 30 reads and
  30 parses of one source file. The defining file is now read and parsed once per
  extractor instance and every action is answered from that parse; per-action
  chunk output is byte-identical.

- **Event extraction reads each file once per run (P2).** `EventExtractor`
  re-read every publisher/subscriber file for every event that referenced it
  (once per event in pass 2, on top of the pass-1 scan), so a widely-shared file
  was read once per event. Both passes now share one read per path per run.

- **Rake task extraction reads and parses each `.rake` file once per run
  (P9a).** `all_definitions` — the sibling-definition index built on the first
  `sibling_definitions` call — re-read and re-parsed every `.rake` file the main
  extraction path had just handled. Both paths now share a memoized read+parse.

- **GraphQL model-reference scanning makes one pass per type file (P9c).** The
  constant follow-up check ran one full-source scan per unique capitalized
  constant; one combined scan now collects the constants followed by a model
  call. Emitted dependencies are unchanged.

- **Git metadata batching sends each pathspec once (P9d).** Multi-unit files
  repeated their path in every 500-path git log batch; `batch_git_data` now
  deduplicates before slicing. Output is keyed by relative path and unchanged.

- **User search regexes are time-bounded (P5).** `search` compiled the query as
  a raw Ruby regex with no time limit, so a pattern with catastrophic
  backtracking could stall the dispatch thread indefinitely. On Ruby 3.2+ the
  compiled pattern carries a 1s per-match limit; an overrun aborts the scan
  into a partial response with a note instead of hanging. Invalid patterns
  still fall back to an escaped literal match.

- **`dependency_graph.json` parses once per generation (P6).** The Index
  Server's `dependency_graph` and `raw_graph_data` each parsed the same file,
  holding two copies of a large graph per generation; the typed graph now
  builds from the single raw parse. Because `raw_graph_data` exposes that
  shared parsed object, Woods recursively freezes it before publication so a
  caller cannot mutate nested nodes or edges and corrupt later graph reads.

- **JSON temporal snapshots are pruned by retention (P8).** `snapshots/`
  wrote one file per SHA and never pruned, growing unboundedly on long-lived
  repos. Capture now keeps the newest `WOODS_PAYLOAD_RETENTION` snapshots
  (default 3, same variable and default as payload retention), and the bound
  holds even when the just-captured snapshot's timestamp ties or precedes
  older entries; `diff` and `unit_history` beyond the retention window
  return empty.

- **Redis session-tracer eviction uses a recency ZSET (P4).** `prune_sessions`
  read every candidate session's history on every record once `max_sessions`
  was reached (up to 1000 session reads per request). The `woods:sessions`
  index is now a ZSET scored by each request's timestamp, so eviction touches
  a bounded window and never reads session histories. A legacy SET index from
  a previous version migrates automatically on the first record through a
  single atomic server-side script, so concurrent writers racing the legacy
  index cannot erase each other's members or fail mid-migration; eviction
  order follows oldest last request for newly scored members. Migrated members
  receive score zero and evict lexicographically until recorded again (B-160).
  Adds a live-Redis contract spec
  (`spec/session_tracer/redis_store_live_spec.rb`, `WOODS_RUN_LIVE_BACKENDS=1`).

### Documentation

- **The documentation set is restructured for a cold reader** (from the
  2026-09-03 documentation review). The README opens with the pitch and
  reaches setup before any migration content, links Why Woods, and points
  1.x users at the upgrade guide instead of restating it;
  `docs/ARCHITECTURE.md` is renamed `docs/INTERNALS.md` (ending the name
  collision with generated self-analysis output); Troubleshooting's quick
  reference sits under its intro; the FAQ, tool cookbook, and configuration
  reference open with question/scenario/options indexes; reference-doc
  headings use sentence case; the release-cutting runbook lives in
  CONTRIBUTING.md; and implementation plans moved under `docs/design/`.
  `woods:self_analyze` no longer emits `call-graph.md`, `dependency-map.md`,
  and `dataflow.md` — byte-identical duplicates of sections
  `architecture.md` already embeds (13k generated lines removed).

- **The distributed plugin grows from three skills to five, with upgrade
  coverage and reworked triggering** (plugin 2.2.0). `woods-investigate`
  triggers on audits, code reviews, investigations, debugging, onboarding,
  and change-impact assessment, distilling AGENT_GUIDE.md's tool-selection
  workflow so index consumption — not just setup — has a skill.
  `woods-agent-enable` wires Woods into a repository's own agent tooling:
  project MCP configuration, index-first guidance in CLAUDE.md/AGENTS.md,
  and an optional project skill seeded from real cluster/pagerank output.
  `woods-setup` now covers the 1.x→2.0 upgrade path (clean re-index, no
  in-place durable-index upgrade, full re-embed) and triggers on upgrades.
  Every skill description states what the skill does as well as when to use
  it, and skill prose no longer hardcodes a patch-precise version floor or a
  pinned MCP protocol date: the marketplace entry is the authoritative
  minimum, and skills operate against the preflight-recorded installed
  version.

- **`woods-mcp-start` is described as what it is: a preflight wrapper (MCP-10).**
  It validates the index directory and published manifest, then `exec`s
  `woods-mcp`; there is no supervision and no restart loop. The "self-healing
  MCP wrapper" description in the header comment and the CLAUDE.md architecture
  table is gone. (`docs/MCP_SERVERS.md` and `docs/DOCKER_SETUP.md` already
  described it accurately.)
- **Reload documentation drift (MCP-7).** `Bootstrapper.populate_vector_metadata`
  named `populate_reloaded_vector_metadata`, a method the M7 transaction removed;
  `Ranker#invalidate_pagerank_cache!` claimed a bootstrapper caller that does not
  exist (the transaction installs a fresh Ranker instead, deliberately). Both
  comments now describe the current design; `invalidate_pagerank_cache!` is
  re-documented as an API for direct embedders that repoint a Ranker's graph
  store without rebuilding it.
- **The unreleased-2.0 story is legible from the repository root.** `README.md`
  gains a version banner naming both the documented 2.0.0 line and the published
  1.6.1 gem, a "What's new in 2.0" comparison table, and a compact upgrade
  checklist; `docs/UPGRADING_TO_2.md` covers the Notion physical-column re-sync,
  the new task exit codes, the incremental baseline guard, and `reload`'s
  write-access requirement; every claim that expires at tag time is wrapped in a
  `release-state` fence, listed in the new release note in `docs/README.md`.
- Clarify that source literals and optional session traces can contain sensitive information, and correct the session FileStore configuration example.
- Qualify the `~> 2.0` installation examples for stable releases and direct prerelease adopters to the exact published version in the README release table. Keep agent setup and plugin guidance aligned with installed-version capabilities; clarify that the refresh-hook deadline starts after complete event input is collected and queued.
- Correct watcher retry guidance to include heartbeat-driven recovery, identify
  session identity corrections as available in 2.0.0.beta3, and align the
  coding-agent Docker synopsis with the container-first setup guide.
- Scope orphan results to recorded relationships, document the limits of artifact
  permission defaults, correct Claude Code worktree registration guidance, and
  expose embedding-free lexical retrieval in the MCP tool cookbook.
Update the distributed agent guides to identify Woods 2.0.0.beta3 capabilities and plugin 2.3.36 hook recovery accurately, while preserving installed-version and schema checks.
- Clarify that beta/RC development retains the last prepared version, source
  candidates require Git revision evidence, and development reopening applies
  only after a final release. Release transitions and version ordering are unchanged.
Add a guide mapping automatic index maintenance to the canonical watcher, Docker,
Grove, MCP, freshness, and client-hook documentation. Correct startup/idle-revival
claims, explain managed versus external supervision and portable setup ownership,
and require observed updates in the installation handoff. Update the paired plugin
guidance with installed-version checks for [#538](https://github.com/lost-in-the/woods/issues/538).
- Prepare the installation guides and plugin capability notes for the final
  2.0 release while retaining installed-version and publication checks. Correct
  backend pairing, incremental scope and timing, execution-coverage, and token
  estimation claims so the guides describe the implemented contracts. Preserve
  typed identity in lookup examples and explain provider-free lexical retrieval
  in the FAQ.
- Clarify that `trace_flow` addresses an exact indexed unit, optionally followed by `#method`. Bare names can select factories, and receiverless local calls may remain unexpanded; flow output does not prove runtime execution or complete call coverage.

### Upgrade Notes

This is a major release: the full-gem review (#210) corrected how several extractors
derive unit identifiers, which changes the index format's observable contract.

- **Unit identifiers have changed shape.** Namespaces are now derived correctly by a
  position-aware nesting parser (#174), abstract-model and mixin-module artifacts no
  longer leak into names, and GraphQL inner classes are no longer folded into
  identifiers (#194). Concretely: a state machine that indexed as `Payment::aasm` is now
  `Billing::Payment::aasm`; a service that indexed as bare `IssueInvoice` is now
  `Billing::IssueInvoice`; concern units are no longer misnamed `ClassMethods`.
  **Anything that cached the old identifiers will miss**: saved retrieval queries,
  external notes, exported Notion pages and Unblocked documents, MCP clients holding
  identifier lists.
- **The remedy is one clean re-index**: `woods:clean` followed by `woods:extract`
  (then `woods:embed` if you embed, and a re-export if you sync Notion/Obsidian/
  Unblocked — the exporters reconcile renamed units as delete-plus-add).
- **Durable vector stores are now reconciled against extraction output** (#211). The
  first `woods:embed` / `woods:embed_incremental` after upgrading will **delete** vectors
  for units the extraction no longer produces — including every unit the identifier
  renames moved. Deleting more than 30% of the store (or purging into an empty load) is
  refused with an explanation; `WOODS_ALLOW_PURGE=1` overrides after you've confirmed the
  deletion is intentional. On a rename-heavy index, expect to need it once.
- **An embedding-dimension mismatch now refuses to embed up front** (#214).
  `woods:embed` compares the provider's dimension against what the store actually holds
  (pgvector's column type, Qdrant's collection config) before embedding anything, raising
  `Woods::MCP::DimensionMismatch` with both widths — instead of embedding everything and
  failing per-row on insert. If you changed `embedding_model` at some point and it
  "worked", this check may now surface the latent mismatch; the remedy is a full re-embed
  into a store created at the new width.
- **New environment variables**: `WOODS_ALLOW_PURGE` (override the vector purge guard,
  above) and `WOODS_NOTION_FORCE` (bypass the Notion sync manifest for one run, forcing
  a full re-push).

### Changed

- **Release flow: `main` carries an alpha development marker.** `Woods::VERSION` is
  `X.Y.Z.alpha` between releases, so `main` never claims a released version and the
  gemspec points its source, changelog, and documentation URIs at the branch rather
  than at a tag that does not exist. A release is an explicit commit plus a tag:
  `bin/rake "release:prepare[<version>]"` bumps VERSION, folds `## [Unreleased]` into
  `## [<version>] - <date>` with one block per `###` heading, restates the documentation
  fences (renamed from `v2-unreleased-note` to `release-state`, now driven by VERSION
  rather than by hand), regenerates the surface inventory, and prints the tag and
  dispatch commands. `bin/rake "release:reopen[<next>.alpha]"` reopens development after
  a release. `spec/release_v2/version_state_spec.rb` enforces the state on every commit,
  both release validators refuse an alpha tag, and the `release` task `bundler/gem_tasks`
  installs is blocked: nothing is published from a laptop. Betas and release candidates
  are supported states, and RubyGems treats them as prereleases, so a `~> 1.6` or
  `~> 2.0` constraint never resolves one. See the release flow section of
  `CONTRIBUTING.md`.

- **Dead code removed.** The unwired formatting adapters (Claude, GPT, Generic),
  console job/cache adapters, `StubBridge`, `HealthCheck`, `Instrumentation`,
  `Notion::Mapper`, and a dozen spec-only methods are gone. `config.add_gem`
  now warns like `config.extractors`: accepted, not implemented.
- **Docs rewritten for readability**: shorter sentences, tables for
  comparisons, no em-dashes, one owner per fact. The MCP 2026 handoff document
  was folded into the strategy ADR.

- **The packaged gem ships only user-facing files.** Internal release machinery
  (`lib/tasks/release_v2.rake`, `lib/woods/release_v2/`) and non-user-facing
  documentation subdirectories are excluded from the package; the repo keeps
  them for CI. Historical build-phase design documents were removed from
  `docs/` for the release and remain in git history.
- **The Claude plugin releases with the gem.** `plugin.json` is 2.0.2.
- **`config.extractors` warns when set.** The knob is accepted for forward
  compatibility but extractor selection is not implemented; all extractors run.
  Docs no longer teach it as a live setting. The unused `log_level` accessor
  is removed.
- **`woods-mcp-start` no longer pins the MCP protocol version.** It defaulted
  `MCP_PROTOCOL_VERSION` to `2024-11-05` — the oldest revision there is — which silently
  opted every user out of four protocol revisions. The SDK server is dual-era, answering
  `initialize` for legacy clients while serving `server/discover` and per-request metadata
  for modern ones, so the unpinned server is the *more* compatible one. The variable
  remains as an escape hatch and now announces itself on stderr when set.
  **No action required:** legacy clients keep working, and no re-extraction or re-embedding
  is implied — no on-disk artifact format changed.

- `woods:watch_status` no longer depends on `:environment`. It reads one small JSON file, and
  the point is that a worktree hook can call it *before* deciding whether to do real work —
  paying a full Rails boot to find out cost more than the sync it exists to avoid.
- `WOODS_WATCH_POLL=1` forces the polling backend. `docs/WATCH_DAEMON.md` told container hosts
  watching a bind mount to do this; nothing exposed it. `WOODS_WATCH_IDLE_TIMEOUT` and
  `WOODS_WATCH_CATCH_UP` are exposed on the rake task for the same reason.
- The debounce window now genuinely coalesces. The watcher callback merges into a pending set
  and returns, so a save, the formatter's rewrite and the linter's touch become one cycle
  rather than three — previously `settle` only delayed the first of the three.
- `spec/reload_policy_spec.rb` derives its samples from the `PathDispatcher` rules rather than
  a hand-written list, so a rule added for a new extractor is covered without editing the
  spec. `spec/support/index_comparison.rb` compares PageRank *values* (to 6 dp) rather than
  just keys — comparing keys alone said nothing about the modify-only operations most likely
  to leave scores stale.
- `GraphAnalyzer` output is now a pure function of graph content. `hubs` breaks ties on
  identifier instead of graph-insertion order, and `bridges` samples from a sorted node list,
  so two extractions of the same tree publish the same analysis.

- New `Woods::Extractors::LineNeutralizer`: the quote-aware comment stripper (formerly private to
  `SharedDependencyScanner`) plus string- and heredoc-blanking variants, shared by SourceNesting,
  the rake and factory parsers, and CallbackAnalyzer.
- New `Woods::Extractors::ReferencePatterns`: the namespace-capable service, mailer, and job-enqueue
  regexes, shared by `SharedDependencyScanner`, `JobExtractor`, and `CallbackAnalyzer`.

- **`FlowPrecomputer`'s `fail_closed:` switch is gone (EXTB-14).** Both callers
  passed `true` and CLAUDE.md documents both paths as fail-closed, but the YARD
  still promised the full path a "log-and-skip contract" and the
  `Rails.logger.error` branch it described was dead code. Flow assembly now always
  raises `Woods::ExtractionError` on a per-action failure.

- **An unlisted integer tool parameter fails the server build with a named error
  (MCP-8).** `ToolContract::INTEGER_BOUNDS.fetch` raised a bare
  `KeyError: key not found: "count"` at `Server.build`, with no pointer to the
  table that needs the entry. It now raises an `ArgumentError` naming the tool,
  the property, and `INTEGER_BOUNDS`.

- CI gains a `c-locale` job running the artifact-reader specs (`spec/mcp`,
  `spec/feedback`, `spec/session_tracer`, `spec/evaluation`) under `LC_ALL=C`. The
  runners default to a UTF-8 locale, so the whole encoding family could regress
  with the suite green.
- Three specs that simulate an unreadable/read-only path with `chmod` now skip as
  root, where `chmod` is ineffective (`spec/operator/pipeline_guard_spec.rb` x2,
  `spec/mcp/tasks/pipeline_tasks_spec.rb`).
- `docs/backlog.json` gains B-140..B-163: the seven prior-audit deferred lows that
  never received IDs (R2-2 — L3, L7, L12, L13, L14, L15, L21) plus seventeen
  deferrals from this audit (CORE-3, CORE-5, EXTA-7, EXTA-9, EXTA-11, EXTA-13,
  EXTA-15, CON-4, STO-7, STO-10, STO-14, INF-5, INF-6, INF-13, R2-4, R2-5, R2-6).

- **STO-12**: Corrected the `Storage::Snapshotter` doc comment: `Snapshotter::Metadata.validate_store!` can use plain `respond_to?` only because `MetadataStore::Interface` defines neither `#each_entry` nor `#bulk_load` — adding either stub would silently convert the check into the B-108 bug. `spec/storage/snapshotter/vector_spec.rb`'s float-truncation tolerance block (which passed whether or not the load raised, stale since the M10 fix) now asserts the raise.
- **Payload durability moved from every file to the generation pointer.** `AtomicFile.write`
  fsynced the temp file and the containing directory for every file it wrote, so a full
  extraction of a large application paid two forced flushes 8323 times: 71.3s of the write
  phase for 8000 files on btrfs, against 1.0s for one filesystem flush. Payload writes (unit
  files, type indexes, the dependency graph, the graph analysis, the manifest, the summary,
  the flow documents) now skip both, and `publish_generation` calls the new
  `AtomicFile.sync_directory_tree` on the payload directory immediately before writing
  `generation.json`.

  The guarantee that replaces the old one: **when `generation.json` is durable, every file
  in the payload it names is durable.** What is given up is an individual payload file being
  durable before the pointer exists, and nothing reads a payload file in that window, since
  every reader resolves through the pointer and a crash there leaves an unreferenced partial
  payload the next run prunes. `generation.json` itself, the watch daemon's status file, the
  update check cache, the Obsidian and Unblocked exports, Notion sync state, temporal
  snapshots, embedding checkpoints and MCP task records all keep the per-file fsync: their
  readers do not go through the pointer. The gem mapper's self-map publishes through the
  same pointer but keeps its per-file fsync for now; it is a small payload and adopts the
  single flush in a follow-up.

  `sync_directory_tree` tries `syncfs(2)` through Fiddle, then `sync -f <dir>`, then a bare
  `sync`, then an `fsync` on every file in the tree, and returns which one ran. The last
  resort is what keeps this honest: the chain never silently does nothing, it only gets
  slower. Fiddle is required inside a rescue and stays out of the gemspec, since it is a
  bundled gem from Ruby 3.5. `bench/atomic_write_bench.rb` measures all four modes.

- **Seeding a payload creates each directory once rather than once per file.**
  `PayloadStore#clone` ran `FileUtils.mkdir_p` before every file it replicated.
  `Pathname#find` visits a directory before its children, so the directory branch had
  already created every parent a file could need. 8001 files across four type directories
  on btrfs: 0.906s before, 0.847s after.

- **Cycle detection is capped, and says so.** `GraphAnalyzer#analyze` runs on every
  extraction regardless of the change set, and enumerating every cycle was the largest
  part of it: one cycle per DFS back-edge, uncapped in count and in length, each
  canonicalized by joining a path that on a deep DFS is thousands of nodes long. Two new
  config keys bound it, `graph_cycle_limit` (default 500) and `graph_cycle_max_length`
  (default 50, in distinct nodes); either firing sets the new
  `stats.cycle_limit_reached` in `graph_analysis.json`. Set either to `nil` to remove
  its cap and restore exhaustive enumeration. Signatures are now keyed by a digest of
  the rotated cycle rather than the joined path. On a synthetic 8201-node graph, cycle
  detection went from 8.6s to 0.4s.
- **Bridge detection reuses its work.** `bfs_shortest_path` carries parent pointers
  instead of enqueueing a copy of the path so far for every node it reaches, and forward
  adjacency resolves through a per-analyzer memo instead of being re-derived on each of
  the 200 sampled traversals. Output is unchanged. On the same graph, bridges went from
  2.2s to 0.6s and the whole report from 3.1s to 1.0s.
- **Flow assembly caches loaded units and parsed sources.** One `FlowAssembler` serves a
  whole precompute run, but nothing was cached across it: a unit's JSON was re-globbed
  and re-parsed on every expansion, and its source re-parsed once per action of every
  controller that reached it. Three per-instance LRU memos (unit data, whole-source AST,
  and the method index derived from it) bound at 1000 entries each. On 435 controllers x
  7 actions over 3000 services, precompute went from 20.5s to 3.8s.
- **The manifest and `SUMMARY.md` read each type index once.** Both derive their totals
  from the per-type `_index.json` files and run back to back at the end of every
  incremental run, so every index was globbed, read and parsed twice. An unreadable index
  still drops that type from both, now with one warning instead of two.
- **The incremental flow refresh is scoped to the flow assembly radius.** Flows were
  reassembled for every controller in the run's touched set, and the touched set is the
  graph's whole reverse closure, so one leaf edit re-ran flow assembly for nearly every
  controller in the app. A flow document reaches `FlowPrecomputer::DEFAULT_MAX_DEPTH`
  units, so the run now walks the pre-change graph to that same depth and reassembles
  only the controllers inside it. Controllers outside it carry their
  `metadata[:flow_paths]` annotation forward out of the previous flow index rather than
  losing it. A targeted `refresh`, a routes re-run, and a controller whose action set no
  longer matches the index all still reassemble in full. On 50 controllers over a
  50-service chain in the dummy app, one edit at the far end went from 50 controllers
  reassembled to 3 plus 47 carried.
- **`graph_sha` is digested from the bytes written.** `graph_analysis.json`'s digest of
  `dependency_graph.json` came from reading the file back off disk, one whole-file read
  per run of an artifact that on a large app is tens of megabytes, to digest bytes the
  run had just serialized. The value is unchanged.
- Clarify the existing search-regex timeout exclusion: Ruby 3.0/3.1 remain
  supported without a per-match time bound. Run the Index MCP process on Ruby
  3.2+ for the one-second per-match limit; no runtime mitigation was added
  for older interpreters (B-161).

- Reduce payload-clone allocation and traversal overhead while preserving
  hardlinks, copy fallback and immutable generation ownership (#305).
- Make extraction profiling additive: report git enrichment, reconciliation,
  finalization, pointer publication and retention separately, with a distinct
  whole-run wall-time line (#305).
- Expand opt-in refresh hooks to the shared extraction input rules, including
  services, controllers, jobs, views, locales, and supported tests/lib paths.
  Restart inputs request fresh full extraction. Preserve queued edits across
  failures and daemon deferral, bound the worker lifetime, and carry JSON batches
  through Docker command prefixes without host-bundle or environment-forwarding
  assumptions. Existing manual incremental and watch behavior is unchanged.
Add a trusted, disabled-by-default release profile for the supported 1.6.2 security maintenance line. Publication requires a separately reviewed exact candidate SHA pin on main, all fixed maintenance CI rows, and the existing immutable artifact and protected publication safeguards. The v2 release path retains its existing requirements.

### Fixed

- **The release contract specs pass in every version state.** `spec/release_v2`
  copied this checkout's `CHANGELOG.md`, `README.md`, `CONTRIBUTING.md`, and
  `docs/UPGRADING_TO_2.md` into its temporary repository, so eleven examples
  assumed the checked-in tree was an alpha with a non-empty Unreleased section.
  A release commit produced by `release:prepare` therefore could not pass its
  own specs, which defeats the flow. The transition specs now run against a
  self-contained fixture (`spec/fixtures/release_repository`), each of them
  keeps one example that reads this checkout and asserts only the invariants of
  the state it finds, and `spec/release_v2/release_state_matrix_spec.rb`
  generates the alpha, prerelease, and final states from the fixture in one run
  and checks all three plus the running checkout against the same invariants.
  The gemspec metadata example asserts the ref rule (`tree/main` for an alpha,
  `tree/v<VERSION>` otherwise) instead of a fixed state.

- **Components outside the eager-load paths are indexed.** `PhlexExtractor` and
  `ViewComponentExtractor` discovered units from `component_base.descendants`
  after `eager_load!`, so a component under an autoloaded but not eager-loaded
  subtree of `app/views` was never a descendant and never indexed. Both now ask
  the autoloader for every Ruby file under the component directories first, and
  the directory list is configurable through `config.component_paths` (default
  `app/components`, `app/views/components`, `app/views`; an empty array walks
  nothing). Nested directories collapse into their ancestor, and one debug line
  per run reports files whose directory is not on an autoload path. The
  ViewComponent path is skipped entirely when `ViewComponent::Base` is
  undefined.
- **Git enrichment refuses to invent history it cannot read.** Over a
  containerized linked worktree, `git rev-parse --git-dir` succeeds while no ref
  resolves (the private git directory reaches the shared one through a relative
  `commondir` pointer), `git log` exits 0 with no output, and every unit was
  written with `commit_count: 0` and `change_frequency: "new"`,
  indistinguishable from a file that was never committed. Enrichment now
  requires `git rev-parse HEAD` to succeed: when it does not, the git keys are
  omitted from every unit, provenance records `"unknown"`, and one warning names
  git's own reason. `docs/TROUBLESHOOTING.md` and
  `docs/CONFIGURATION_REFERENCE.md` state that `GIT_DIR` alone is not enough for
  a linked worktree.
- **`dependents` and `dependencies` are bounded and say when they truncate.**
  Both tools now return at most 50 traversal nodes by default, accept `limit`
  and `offset` like `graph_analysis`, and print the same
  `Showing N of M (truncated)` line; their descriptions name `depth`, `types`
  and `via` as the controls that shrink an answer rather than page it. Every
  partial answer carries `nodes_total`, the last page of a walk included, so a
  page is never mistaken for a complete result. Rows carry the unit's database,
  but only in a graph that spans more than one, so a single-database index
  renders exactly as before.
- **`graph_analysis.json` states its own volatile-dependency cap.**
  `stats.volatile_dependencies_limit` (20) now sits beside
  `stats.volatile_dependency_count`, so a reader of the truncated
  `volatile_dependencies` array can tell a page from the whole population.
  `docs/INTERNALS.md` gains a table mapping every analysis section to its stat
  key and naming which sections the artifact caps.
- **`graph_sha` is now a function of graph content, not of registration order.**
  `DependencyGraph#to_h` sorted neither the members of `reverse`, `file_map` and
  `type_index` nor the keys of any section, and the extractor wrote PageRank in
  node-registration order, so a no-op incremental run republished an identical
  graph under a new digest and every consumer caching on `graph_sha` redid its
  work. The incremental equivalence oracle now compares `graph_sha` as well.
- Respect MySQL session quote modes throughout Console SQL checks, including
  `ANSI_QUOTES` and `NO_BACKSLASH_ESCAPES`, without rejecting ordinary escaped literals.
- Preserve absolute Ruby constants through both AST backends and static-map resolution.
- Compare evaluation baselines against public names after typed storage transitions.

- Preserve coexisting typed units through embedding, checkpoints, retrieval and
  snapshots. SQLite migration 007 retains old snapshot rows; older JSON snapshots
  remain readable. Remove metadata when the corresponding vanished vectors are pruned.
- Keep precomputed flows for namespaced and underscore-named controllers separately
  addressable, and resolve known lexical module dependencies in the static self-map.
- Remove machine-specific session and host instructions from shared contributor context.
- Keep release-inventory drift tests from temporarily modifying real source and guide files.


- **Wrapper-nested classes no longer collide on one identifier.** A file under
  a managed autoload path is now named for the constant its path spells
  (Zeitwerk-governed naming): `app/services/domain/container/parser.rb`
  declaring `module Domain; class Container; class Parser` indexes as
  `Domain::Container::Parser` instead of the wrapper `Domain::Container`.
  Previously every sibling under the same wrapper indexed as the wrapper and
  same-type dedup silently dropped all but one. The source parser remains the
  fallback for unmanaged or unconventional paths, and extraction now aborts
  naming both file paths when one type+identifier is still derived from two
  different files. **Re-extract after upgrading** — embeddings, exports, and
  saved queries keyed by the old identifiers need regeneration.

- **Console stdio setup now explains production token validation.** Stdio clients do
  not send the HTTP bearer token, but Rails still requires a 32-character-or-longer
  `console_mcp_token` at production boot whenever Console MCP is enabled. The upgrade,
  direct, Docker, FAQ, and agent setup paths now state that boundary explicitly.

- **Console SQL gate no longer has MySQL comment and dollar-quote blind spots.**
  `SqlNoiseStripper` did not know `#` line comments or `/*! ... */` executable
  comments (both live SQL on MySQL), and treated a `$` inside a PostgreSQL
  identifier as a dollar-quote opener, so a blocked table could be hidden from
  `TableGate`. The `TABLE name` statement form was never scanned at all. All
  four are closed, with the `#` rule gated on the MySQL dialect.
- **Redacted columns are refused as query inputs, not only masked on output.**
  `console_aggregate(column:)`, scope keys (including `_matches`), `find(by:)`,
  and `recent(order_by:)` accepted `console_redacted_columns`, which gave a
  plaintext aggregate or a comparison oracle over a secret.
- **The MySQL console timeout no longer leaks into the host's connection pool.**
  `SET max_execution_time` is session-scoped and survives rollback; the prior
  value is now read and restored in `ensure`.
- **Console SQL validation stops rejecting columns named `do`, `start`,
  `lock`, `release`, or `handler`.** Forbidden statement keywords now match only
  at a statement-leader position. `EXPLAIN ANALYSE` (the PostgreSQL spelling) is
  rejected like `ANALYZE`. `console_association_count` gates the rendered SQL, so
  a blocked `through` table is refused.
- **Long-running MCP tasks no longer expire the moment they complete.** Terminal
  task ttl is measured from the terminal transition, not from creation. A task
  minted under a different boot identity (a container) is left alone by a host
  reader instead of being marked failed.
- **Extractor accuracy batch.** `permitted_params` no longer leaks across method
  bodies (and reads Rails 8 `params.expect`); GraphQL complexity is read from a
  real match; per-file GraphQL classification agrees with the runtime pass;
  `form_action` edges stop at `do`/`end`; `SourceNesting` pops on `end.freeze`;
  `render :partial => 'x'` resolves the real partial; a rake task whose name
  contains `do` no longer swallows its neighbours; inline-namespaced migrations
  are extracted; mounted engines are unwrapped from `Mapper::Constraints` so
  `mounted_path` is populated, and `Rails::Application` is no longer reported as
  an engine.
- **An empty vector dump no longer refuses to boot.** `woods:embed` over an empty
  payload wrote `dimension = 0` and every later boot raised `DimensionMismatch`.
- **Storage hardening.** Interface stubs are no longer probed with `respond_to?`
  (B-108) in the retryable provider, builder, indexer, and ranker; Notion
  read-only POSTs retry on a network failure; the watch daemon's stale-claim
  reclaim checks the claim inode before removing it and falls back to an
  exclusive create where `File.link` is unsupported; `InMemory#delete_by_filter`
  honours array filters like `#search`.
- **Task orphan detection compares pid namespaces, not only boot ids.** Docker
  on Linux shares the host kernel boot id, so a host reader could judge a
  container's task by an unrelated host pid. The producer identity now carries
  `/proc/<pid>/ns/pid`, and a task from another namespace is left alone.
- **Daemon claim reclaim runs under an `flock`.** A byte comparison before the
  delete still left a read-then-unlink window where two starters could both
  end up as claim owners; the whole reclaim-and-create loop is now one
  critical section on a sidecar lock file, released by the kernel on death.
- **Snapshot capture retries a locked SQLite database.** SQLite skips the busy
  handler in its deadlock-avoidance case, so two concurrent captures could
  fail at `BEGIN IMMEDIATE` despite `busy_timeout`. Three bounded attempts.
- **`woods:clean` and `woods:validate` no longer raise `NameError` in a host
  app.** `woods.rake` reached `Woods::Generation` through the extractor, which
  those tasks never load. Caught by every woods-testbed variant.
- **The daemon's stale-claim race guard compares bytes, not the inode.** Linux
  reuses a freed inode for the next file in the directory, so the inode check
  let a just-replaced live claim be deleted. Failed on CI, passed on macOS.
- **Routes that differ only by constraint are all indexed.** The identifier is
  `VERB /path`, qualified by request constraints when the route has any:
  `GET /users [subdomain=api]`, `GET /users [format=json]`, `constraint=proc`
  for a callable. Routes that still collide are numbered in route order
  (`GET /users #2`) instead of being dropped. Unconstrained routes keep their
  old identifier; a constrained one changes, so the clean re-index above
  covers it.
- **A rake task reopened in two `.rake` files is one unit**, the way Rake sees
  it: its source carries every definition, `metadata.defined_in` lists the
  files, and a per-file incremental run produces the same merged unit as a
  full run. Previously the second file overwrote the first.
- **`woods:validate` and `Resilience::IndexValidator` are one implementation.**
  The task now runs the class, which gained the task's manifest-count,
  unit-file, file-path, and dependency-graph checks (`app_root:` opts into
  the file-path check).
- **`EXPLAIN (FORMAT JSON) SELECT` is accepted.** The option list was read as
  a call to a function named `EXPLAIN`. `EXPLAIN ANALYZE` in any form is
  still refused.
- **Class names are position-aware in every file-scanning extractor.** Jobs,
  serializers, decorators, policies, Pundit policies, managers, and validators
  took the first `class` token in the file, so `module Billing; class ChargeJob`
  indexed as bare `ChargeJob` (and the class-based second pass then added a
  duplicate `Billing::ChargeJob`), while the decorator scanner joined every
  `module` token, including helpers nested inside the class. All of them now
  go through `SourceNesting#qualified_first_class_name` (#174).
- **Policy `evaluated_models` no longer invents models from parameter syntax.**
  `def initialize(order, user = nil, strict: false)` produced `Nil`, `Strict`,
  and `False` model edges; only bare positional parameters are read now.
- **The release gate requires the booted-extraction matrix.**
  `script/validate-release-run` did not list the `rails-matrix` CI job, so a
  red Rails 6.0 to 8.1 row could not block a release.
- **Spec order no longer leaks a nil `Woods.configuration`.** Four spec files
  nil it out in `after` hooks; `spec_helper` now restores whatever each example
  started with, which fixes two seed-dependent failures in `extractor_spec`.

- **Every MCP entry point boots a payload-layout index.** The #226 layout moved
  `manifest.json` into `payloads/gen-<N>/`, but `woods-mcp`, `woods-mcp-http`,
  `woods-mcp-start`, the retriever's graph hydration, and the operator status
  reporter still looked for root-level artifacts: a fresh 2.0 extract was refused
  at boot with "Run `rake woods:extract` first", the retriever's graph store
  hydrated empty (silent loss of PageRank and graph expansion), and status read
  `:not_extracted`. All five now resolve through the generation pointer, with the
  legacy flat layout still accepted.
- **MCP `reload` no longer crashes the stdio server on pgvector/Qdrant.** The
  reload metadata backfill guarded on `respond_to?(:each_entry)`, which the
  vector-store interface answers true for while raising `NotImplementedError`
  (the B-108 anti-pattern); on stdio that unwound the transport loop and killed
  the process. The guard is now an ownership check.
- **Wholesale replacement prunes by `(identifier, type)`.** The #225 typed-graph
  work missed one call site: a factories (or any wholesale) re-run removing a
  vanished unit deleted every type sharing the identifier, so a same-named
  Scenic view's node and JSON file vanished from the index until a full run.
  Colliding identifiers also now serialize dependents on every sharing unit and
  carry each type's own git metadata instead of one type's history.
- **Incremental runs abort instead of publishing a collapsed index.** When
  payload creation failed over a payload-born index, the degrade path published
  a near-empty flat root and redirected readers to it. Incremental and refresh
  runs now raise without bumping the generation; full runs keep the flat
  fallback (their write set is complete). Payload seeding also gained the
  cross-device copy fallback, and payload pruning survives a restarted
  generation counter.
- **Woods artifacts are read encoding-safely everywhere.** Twelve remaining bare
  `File.read` sites (extractor incremental path, rake validate/stats/flow, the
  index validator) crashed with `Encoding::InvalidByteSequenceError` under
  `LANG=C` (the documented daemon container environment) on any multibyte byte.
  All now use `AtomicFile.read`.
- **Extraction-family rake tasks honor `config.output_dir`.** They hardcoded
  `tmp/woods` while the embed and export families used the configured
  directory, so a host that set `output_dir` split its index in two silently.
- **The watch daemon captures files changed during startup catch-up.** The
  watcher started only after catch-up finished, so a save during a long
  catch-up extraction was lost until the next edit. The watcher now starts
  first. A dead container daemon's startup claim also no longer blocks a
  host-side daemon forever (host identity is compared before trusting pid
  liveness), and a lock-release failure after a successful cycle no longer
  relabels the cycle as a lock failure.
- **Retrieval ranking and budgeting defects.** RRF source merging demoted
  strong cross-source hits into the supporting section; the framework partition
  never fired for real graph-expansion candidates; empty metadata could shadow
  real metadata; `:within_type_fallback` was reported for types the fallback
  never returned; an empty supporting section stranded ~35% of the token budget;
  keyword scores encoded arbitrary database row order as the dominant ranking
  signal. All fixed; keyword scores now derive from matched-field counts.
- **Console SQL validation stops rejecting English.** Body keyword scans ran
  over string literals, so `WHERE body = 'please update the record'` was refused
  as an UPDATE; scans now run over noise-stripped SQL while comment-hidden
  injections stay caught. `MERGE` joined the forbidden set, recursive writable
  CTEs get the specific error, and the stdio transport passes the table map so
  qualified `table.column` references validate like they do over HTTP.
- **Exporter clients treat ambiguous 503s honestly.** A 503 for a
  non-idempotent create (Notion `create_page`, Unblocked `create_collection`)
  can arrive from an intermediary after the origin committed, so those now
  raise the ambiguous-outcome error instead of retrying into a duplicate; 429
  and idempotent requests retry as before. Notion's `query_all` gained the
  nil-cursor loop guard, and the two clients' retry budgets now agree.
- **Session tracer fairness and hygiene.** The Redis store evicted arbitrary
  sessions at the cap (now oldest-first, matching the file store), and
  client-controlled header values are escaped before landing in the
  session-context document served to agents.
- **Storage edge paths.** Dump-capability detection uses ownership checks
  (typed `InapplicableBackend` instead of a bare `NotImplementedError`), the
  in-memory metadata search no longer matches on injected timestamps, dump
  pruning can never delete the just-promoted dump after a backward clock step,
  and the tasks store sweeps corrupt records older than the TTL.
- **A generation's payload is published atomically (#226).** `generation.json` was
  bumped atomically and last, but it named the output root — a directory of
  independently-written files — so a reader refreshing mid-publish could load a
  unit from generation N+1 beside a manifest from N. Extraction now publishes
  into `payloads/gen-<N>/` and names that directory from `generation.json`, so
  the single atomic write of that file commits the whole payload; a reader sees
  one generation whole, including artifacts it had not read yet. Incremental
  runs seed their directory from the published one with hardlinks, so an
  unchanged artifact costs a directory entry rather than a copy. Three
  generations are retained by default (`WOODS_PAYLOAD_RETENTION`).
  **This changes the on-disk layout.** No re-index is required — the first run
  after upgrading publishes a payload and reading is unaffected, since every
  Woods reader resolves the pointer — but anything outside Woods that reads
  `tmp/woods/manifest.json`, `tmp/woods/dependency_graph.json` or
  `tmp/woods/<type>/*.json` directly must now read `generation.json`, take its
  `payload` value, and resolve relative to the index directory. Files left at
  the root by a pre-2.0 run are stale from the first payload publish onward;
  `woods:clean` removes them.
- **Units of different types no longer collapse onto one graph node (#225).** A Scenic
  view `reports` and a factory `reports` are two units and the index has always written
  them to two files, but `DependencyGraph` keyed nodes on the bare identifier, so
  registering the second destroyed the first's reverse edges, `file_map` entry and
  `type_index` entry. Both now coexist as typed nodes. Deleting one type's source file
  removes that type's node and its JSON only; incremental re-extraction, git enrichment
  and the `dependents` rewrite fan out over every type an identifier names; and the MCP
  traversal tools follow both units' edges and report `types` when an identifier is
  ambiguous instead of picking one silently. **No re-index is required** — the persisted
  graph is unchanged for any index with no shared identifier, and identifiers that are
  shared add a `variants` array that older graphs simply do not carry.
- **Release-hardening batch (2026-08-07, #211–#218, #220):**
  - *Embedding durability:* every pgvector/Qdrant embed run crashed at the very end and
    discarded its work — `Indexer#persistable?` asked `respond_to?(:each_entry)`, which
    the storage interface answers true for by definition; it now asks which module owns
    the method (B-108, #220). Durable stores are reconciled against extraction output on
    full and incremental runs, with the purge guard shared with the dump path (#211).
    Checkpoint hits on durable backends are verified against the store, so switching
    `vector_store` from `:local` to pgvector/Qdrant no longer strands unchanged units
    (#211). Qdrant mutating point operations pass `wait=true`, so a delete is readable
    as deleted (#220). Dimension mismatches are detected before embedding, not per-row
    after (#214).
  - *Extraction fidelity:* blockless factories (`factory :admin, parent: :user`) are
    extracted; abstract models no longer enter the model-name scan (which inflated
    `ApplicationRecord`'s PageRank); `private def` methods are no longer reported
    public; `EventExtractor` no longer mints phantom events from non-Wisper `.on(:sym)`
    calls; `ManagerExtractor` resolves multi-word models (`order_item` → `OrderItem`,
    not `Order_item`) (#215).
  - *Flow/graph determinism:* `find_node_by_suffix` is memoized (was a full-graph scan
    per call) and resolves ambiguous short names deterministically; `case` predicates
    are no longer misattributed as branch operations; `domain_clusters` output no longer
    depends on registration order; vector dumps record the embedding model in the WVF1
    header (#216).
  - *Export hardening:* the Unblocked client redacts its bearer token in error paths and
    describes its per-run (not "daily") budget honestly; `Retry-After` is capped at 120s
    in both export clients; Unblocked citations use the ref recorded in the manifest
    rather than hardcoded `blob/main`, with path segments percent-encoded; Notion aborts
    fast on 401/403 instead of spending the whole cold sync failing per-unit (#217).
  - *Retrieval/observability residuals:* ranking signals no longer go neutral on chunked
    corpora (the ranker now strips chunk suffixes like every other consumer); metadata
    keyword search is case-insensitive on both adapters with the contract pinned by
    shared examples; `IndexReader`'s LRU is thread-safe under the HTTP transport;
    `GapDetector` counts queries, not keyword occurrences; `RedisStore#sessions` returns
    recent sessions rather than arbitrary ones (#218).
  - *MCP:* the `pipeline_extract` tool loads the extractor lazily, so it works in a
    standalone `woods-mcp` process instead of dying in the background with
    `NameError: uninitialized constant Woods::Extractor` (B-110).
- **The evaluation harness is runnable** (#212). `woods:evaluate` existed on no host (its
  rake file was never loaded by the railtie), called accessors that had never existed, and
  no adapter implemented `all_identifiers` for the baselines. It now loads, builds stores
  through the MCP bootstrapper so evaluation reads the same persisted index that semantic
  search serves, and ships an offline end-to-end smoke on the `:fake` provider. The
  ground-truth taxonomy now *is*
  `QueryClassifier::INTENTS`/`SCOPES`, so annotations compare against what the pipeline
  actually classified (#218's open item, closed here).

- **Full-gem review batch (2026-07-30): 30 defects fixed** (#183–#209 and pre-existing
  #149, #150, #169, #170, #174–#178; see each issue for the full analysis). Highlights,
  grouped by blast radius:
  - *Host-app safety:* enabling the documented console-MCP mode no longer 401s the entire
    host application (guards are path-scoped, enablement is decided at request time), and
    the enable flags now work from `config/initializers/woods.rb` (#183).
  - *Retrieval correctness:* type-filtered `codebase_retrieve` no longer returns empty on
    every booted server (symbol-keyed vector metadata on boot and reload, #150); the
    weighted ranking layer actually ranks (live keyword signal, normalized RRF, assembler
    honors ranked order, PageRank memo invalidated on reload, #185); classifier-derived
    target types no longer hard-filter vector search on common English words (#184);
    framework units are no longer duplicated across context sections (#186).
  - *Extraction fidelity:* concern inlining works for compact-style class declarations and
    concern-defined callbacks now yield side effects, for models and (new) controllers
    (#193, #175); a shared position-aware nesting parser fixes namespace derivation in five
    source-parsing extractors (#174); polymorphic associations, ApplicationController
    discovery, cache-call attribution, GraphQL inner classes, YAML anchors, Whenever
    blocks, label-form rake tasks, and `RSpec.describe Klass, type:` test mapping all
    parse correctly (#194, #199–#204, #176); full extraction sweeps orphaned unit files
    so reused output dirs stop over-reporting (#177).
  - *Pipeline integrity:* `rails_source`/`gem_source` route through the real write pipeline
    as a Gemfile.lock-keyed whole-app extractor and `include_framework_sources` genuinely
    gates it (#169); every index writer — `woods:clean`, the embed tasks, MCP
    `pipeline_extract` — now takes the pipeline lock (#170); incremental extraction cannot
    prune units on a failed extractor construction or a degraded eager-load boot (#198);
    the write-skip optimization actually fires (#208).
  - *Embedding durability:* a mis-pointed `woods:embed_incremental` can no longer wipe the
    vector index (30% purge guard + empty-load refusal, #191); non-ASCII identifiers stop
    re-embedding forever (WVF1 ids hydrate as UTF-8, #192); a single 429 no longer aborts
    an embed run — providers are wrapped in the previously-unwired resilience layer with
    Retry-After honored (#188); pgvector works via the documented setup path and dedupes
    in-batch ids (#187, #181); PageRank keeps rank mass for duplicate/unresolvable edges
    (#205); temporal snapshots stop leaking a unit set per same-SHA re-capture (#206).
  - *Robustness:* the embed pipeline, Unblocked manifest, StatusReporter, and flow layer
    survive `LANG=C` and torn files (`AtomicFile` everywhere, #189, #190); flow artifacts
    are portable (relative paths, #190); a standing-down watch daemon no longer clobbers
    the live daemon's status, and the lock heartbeat cannot resurrect a released lock
    (#196, #197); Notion/Unblocked clients no longer retry non-idempotent POSTs on read
    timeout (#150); Notion multi-model sync no longer corrupts the Columns database
    (qualified `table.column` titles with legacy-page adoption, #149); metadata search
    validates field names and escapes LIKE metacharacters (#209).

- **`woods:embed_incremental` no longer discards the vectors it embeds** (B-059, #148). On the
  `:local` and `:shared_filesystem` presets the vector store is in-memory and the dump under
  `dumps/` is the *only* durable copy — but `Indexer#index_incremental` never called
  `persist_snapshot`, while `process_units` advanced `checkpoint.json` regardless. Each
  incremental run therefore embedded changed units into a store that died with the process,
  wrote nothing to `dumps/`, and left a checkpoint claiming the work was done, so no later
  incremental run would ever produce those vectors again: unrecoverable without a full
  re-embed, and silent — stats reported `processed: 1`. An incremental run now hydrates the
  store from `dumps/latest` before embedding and dumps afterwards, so the dump it writes is
  cumulative. The invariant now enforced is that **`checkpoint.json` never advances over a
  unit whose vector was not durably stored**: on the dump-backed path the checkpoint is
  written only after the dump is on disk and the `latest` pointer is flipped (the interval
  checkpoints are suppressed there — a dump is a whole-store snapshot, so there is no partial
  durability for them to record), and a checkpoint hit is honoured only when the hydrated
  artifact actually holds a vector for that unit. A checkpoint that ran ahead of its dump —
  an older gem with this bug, an interrupted promote, a store swap — self-heals into a
  re-embed and says so on stderr. A dump that cannot be read (corrupt file, dimension
  mismatch after a model switch) warns and falls back to re-embedding everything, which is
  the documented remedy for both. Durable backends (pgvector, Qdrant) are unaffected: their
  `store_batch` *is* the durable write, so they keep the interval checkpoints and never
  hydrate.

- **Woods' own JSON artifacts are read as UTF-8, not as the process locale** (#164 review,
  round 4). `AtomicFile.write` uses `binmode` so bytes land verbatim, but a plain `File.read`
  tags the result with the default *external* encoding — US-ASCII in a container with no
  locale set, which is a plain Docker image and exactly where the watch daemon is documented
  to run. The daemon writes status reasons containing em dashes, so one ordinary lock
  contention under `LANG=C` raised `Encoding::InvalidByteSequenceError` out of
  `Watch::Status#read` (which rescued `JSON::ParserError` and `SystemCallError`, neither of
  which that is), taking `woods:watch_status`, the hook sync's daemon-deference check and the
  `woods_status` tool down with it until something rewrote the file with an ASCII-only reason.
  New `AtomicFile.read` is the counterpart to `.write`; `Status`, `Generation`, the daemon's
  pending/graph reads and `woods_status` all go through it, and `Status#read` now also rescues
  `EncodingError`.
- **A cycle that writes an index without publishing a generation now reports degraded**
  (#164 review, round 4). `Extractor#publish_generation` rescues its own failures so a good
  index is not discarded over an unwritable marker — right, but the marker *is* the freshness
  contract, so readers kept serving the previous index while the daemon reported `running`,
  and the next incremental could be a no-op that bumped nothing either. The daemon now
  cross-checks that the number moved when units were written, carries the paths forward, and
  logs at error rather than warn.
- **`graph_analysis.json` no longer depends on registration order** (#164 review, round 4).
  `orphans` and `dead_ends` were emitted in graph-registration order and `cycles` started its
  DFS from the same, so a full and an incremental extraction of one tree published different
  analysis — the opposite of what the docs claimed. The differential harness could not see it:
  its oracle `deep_sort`ed both sides of that file before comparing. Sorting there and
  asserting determinism here cannot both be load-bearing; the analyzer is now genuinely
  order-independent and the oracle compares the file exactly. Guarded by a registration-order
  rotation in `spec/graph_analyzer_spec.rb`.
- **The harness oracle keys units by filename, not by their own contents** (#164 review,
  round 4). `unit_snapshot` keyed on the identifier *inside* each document, so a stale file
  whose identifier a newly-written file also carried collapsed onto one entry with
  last-write-wins — a leftover unit read as no difference at all — and content written under
  the wrong name compared equal while the directories plainly were not.
- **A class removed from a file that still exists is now pruned** (#164 review, round 4).
  Deletion keyed on the source file being gone, which cannot see this: two models in one `.rb`
  with one deleted leaves no missing path, and class-based units register a *convention* path
  derived from the constant name, so the second class was never attributed to the file it
  actually lived in. Nothing in the run removed it, so it outlived every subsequent
  incremental — a permanent divergence from a full extraction. Class-based reconciliation now
  runs in both directions, with removal gated on the eager load having completed: on the
  documented NameError fallback the discovery sets are known-partial, and deleting by the type
  is a far worse failure than a stale unit. The booted harness cannot cover this — Zeitwerk
  unloads only a file's expected constant, so the side-effect class survives the reload and
  the in-process full extraction the oracle compares against emits it too.
- **`RailsReloader#reload!` no longer carries an unreachable interlock wrapper** (#164 review,
  round 4). The call was guarded by `interlock.respond_to?(:done)`, and
  `ActiveSupport::Dependencies::Interlock` has never had a `#done` — so the guard was false on
  every Rails version, the wrapper never ran, and the comment above it described locking that
  was not happening. It is also not needed: `reload!` takes the unload lock itself via
  `class_unload!` → `require_unload_lock!`. Found by writing the first test that drives the
  real reloader instead of a double; it was stubbed in every spec and so ran on zero of the
  seven matrix rows.
- **New GraphQL files are indexed incrementally** (#164 review, round 3). `app/graphql` had no
  `PathDispatcher` rule and GraphQL types are not class-discoverable, so a created type,
  mutation or resolver routed nowhere and never entered the index, and a rename lost the unit
  entirely — #164 gap 1 verbatim, in the one corner the gap-1 fix missed. The coverage guard
  missed it too: `GRAPHQL_TYPES` is its own constant, so deriving the expectation from
  `FILE_BASED` left a hole exactly the size of the bug. The guard now works by subtraction —
  every unit type must be reachable per file, wholesale, or by class discovery, with
  `rails_source` the one stated exception.
- **`resolve_head_sha` no longer folds git's stderr into the SHA** (#164 review, round 3). The
  same `capture2e` hazard as the working-tree probe one method over: a warning on an otherwise
  successful `rev-parse` was concatenated into the value and then compared against the manifest
  as if it were a SHA. The status spec's git stub had also gone dead when the working-tree
  probe moved to `capture3`, so real git was running against `/tmp` in those examples.
- **Startup catch-up now notices deletion-only downtime** (#164 review, round 2). The
  reconciliation scanned mtimes of files that exist, so a file deleted while no daemon was
  running left no trace: the daemon logged "index is current at startup" and the ghost units
  survived until the next unrelated event. Catch-up now also checks the graph's registered
  paths for files gone from disk and, if any, runs one cycle with an *empty* change set — the
  extractor's bounded sweep reaches the ghosts, with the bounds that keep nominal paths
  (Rails < 7.1 `SchemaMigration`) safe from authoritative deletion.
- **The drain guard is an atomic test-and-set** (#164 review, round 2). The re-entrancy guard
  was a check-then-act boolean — the exact race it guarded against: two `listen` callback
  threads could both read `false` before either wrote `true` and run two overlapping drain
  loops. It is now `Mutex#try_lock`; the refused caller's paths are already in the pending set,
  so the winning loop picks them up and nothing is lost.
- **`IndexReader` freshness bookkeeping is safe under a threaded transport** (#164 review,
  round 2). The generation check-and-reload was unguarded check-then-act, and the pin was a
  boolean — under `woods-mcp-http`, whose tool handlers run on the Rack server's request
  threads, two concurrent reads could double-reload or drop each other's caches mid-sequence,
  and the first of two overlapping `with_pinned_generation` blocks to finish unpinned the
  reader for both. The check-and-reload now runs under a per-reader mutex and pins are
  refcounted: invalidation resumes when the *last* pin releases.
- **A cycle that can't land its work no longer loses it** (#164 review). Lock contention
  already carried its paths into the next cycle; a *failed reload* did not. Saving a valid
  `post.rb` while `user.rb` sat half-typed produced one app-wide reload failure covering both,
  and when `user.rb` was fixed the event named only `user.rb` — so `post.rb`'s change never
  reached the index at all. Failed reloads and raising extractions now carry forward too, and
  the drain lives inside `Daemon#process`, so an embedded host gets the same retry behaviour
  `#run` does.
- **A quiet daemon is no longer declared dead** (#164 review). `Status#alive?` disbelieves a
  record older than 15 minutes and only cycle boundaries wrote one, so a healthy daemon
  watching a worktree nobody was typing in read as stopped — and every caller that stands down
  for a live daemon started contending for its lock instead. A heartbeat now re-stamps the
  last published record every 5 minutes, republishing `degraded` as `degraded` rather than
  claiming recovery.
- **The daemon reconciles changes that predate it** (#164 review). It only ever reacted to
  events it personally witnessed, so the documented hook pattern — start a daemon, then sync —
  stood the sync down over changes the fresh daemon had never seen. `Daemon#run` now
  reconciles against the index's own watermark (`generation.json`'s mtime) before waiting for
  its first event. `woods:incremental` also no longer stands down for a *degraded* daemon:
  alive but not updating is not coverage.
- **`woods:refresh` serializes with the other writers** (#164 review). It rewrites the whole
  dependency graph and took no lock, so a refresh racing a daemon cycle silently discarded the
  other's work and then bumped the generation over it — atomic writes don't help, because each
  write is individually intact and the *set* is not. It now runs under `PipelineLock` like
  `woods:extract` and `woods:incremental`, and records its own generation reason instead of
  masquerading as an incremental run.
- **The polling watcher no longer loses a same-second write** (#164 review). Snapshots
  truncated mtime with `to_i`, so a second write inside the same second was invisible
  permanently — there is no later event to catch it — and save-then-formatter at the default
  1s interval is entirely ordinary. Snapshots now carry full-resolution mtime plus size.
- **`IndexReader` no longer misses a same-size generation bump** (#164 review). The freshness
  signature was `[mtime, size]`, and equal size is the daemon's steady state (reason
  `"incremental"` every cycle). On a coarse-mtime filesystem — including the volume-mounted
  Docker deployment the Index Server is documented for — two bumps in one tick were
  indistinguishable and the reader served a stale index indefinitely. The inode is now part of
  the signature, which `AtomicFile`'s rename-per-write guarantees moves.
- **A clean working tree no longer reports dirty** (#164 review). `resolve_working_tree_status`
  used `capture2e`, folding git's stderr into the porcelain output — so any warning on an
  otherwise successful run (a stale `index.lock` notice, `core.fsmonitor` chatter) read as
  uncommitted changes, and the fingerprint tracked the warning rather than the code.
- **Index artifacts are written atomically.** `dependency_graph.json`, `manifest.json`,
  `_index.json` and every per-unit file went through plain `File.write`. With a resident daemon
  writing while resident MCP readers read, a reader could catch a truncated file mid-write;
  all of them now route through `Woods::AtomicFile`.
- **A class-based file moved between autoload directories is no longer dropped for a run**
  (#164 review). Reconciliation ran before pruning, so a file moved with its constant unchanged
  still looked "known" and was not re-extracted, then was pruned for its vanished path.
  `extract_changed` now reconciles once more after pruning.
- The `listen` backend degrades instead of dying: only its setup is wrapped in the
  `WatcherError` rescue, so a failure raised once it is merely parked (including from the
  extraction inside a callback) is no longer relabelled "failed to start", and inotify
  exhaustion falls back to polling. Both watchers also honour a `stop` that races startup.
- The storm threshold counts only paths the reload policy considers actionable — sixty edited
  markdown files plus one model is a one-model change, not a storm.

- **Token estimates now describe the file that is written.** `ExtractedUnit#estimated_tokens`
  measured `metadata.to_json`, which with ActiveSupport loaded applies HTML-safe escaping (`>`
  becomes `\u003e`), while the unit file is written with `JSON.generate`. Any unit whose
  metadata contained a lambda scope was therefore indexed with a token count that described a
  document that was never written — and differed depending on whether a full or an incremental
  run last touched it. Both sides now measure `JSON.generate`.

- **Incremental extraction is now equivalent to a full extraction** (#164, phase 0). Five
  confirmed correctness gaps in `woods:incremental` are closed. They mattered most in an
  incremental CI chain, where the previous graph is restored and `woods:incremental` runs per
  merge: a missed unit propagated forward run over run instead of being erased by the next
  full rebuild.
  - **New files are indexed.** Changes routed only through `DependencyGraph#affected_by`,
    which resolves a path via the graph's file map — populated only from already-registered
    units — so a file that did not exist at the last extraction routed nowhere and was
    silently ignored. A new `Woods::PathDispatcher` supplies the missing direction, path →
    extractor, for file-based types; class-based types (models, controllers, mailers,
    components, channels) are reconciled against each extractor's own runtime discovery set,
    now exposed as `#discoverable_classes`.
  - **Deleted files no longer leave ghosts.** Units whose source file has vanished are pruned
    — unit JSON removed, graph node unregistered, reverse edges withdrawn, type index
    regenerated. Deletions named in the change set are authoritative; a sweep over registered
    paths catches callers whose change set omits them. A rename resolves to delete-plus-add.
  - **Files defining several units reconcile as a whole.** `DependencyGraph`'s file map is now
    multi-valued (`path => Set<identifier>`), so a task removed from a multi-task `.rake` file
    is dropped rather than left behind. Graphs written before this load unchanged.
  - **Whole-app unit types refresh.** `route`, `middleware`, `engine`, `scheduled_job`,
    `state_machine`, `factory`, `event`, and `database_view` are re-run wholesale when their
    trigger paths change, instead of being skipped while the run still rewrote the manifest
    and zeroed `staleness_seconds`. A routes change also re-extracts the types that embed the
    route table (controllers, mailers, components, view templates).
  - **Derived data no longer drifts.** Incremental runs recompute `graph_analysis.json`, and
    refresh each affected unit's `dependents` list and `metadata.git` — all previously
    full-extraction-only. A run that extracts nothing now leaves the manifest timestamp alone
    rather than reporting the index as freshly synced.

- **Assignment-form multi-line conditionals no longer unbalance depth
  tracking.** `block_opener?` counted `if`/`unless` only in line-leading
  position while `case`/`begin`/`do` matched anywhere, so
  `value = if cond … end` popped a frame that was never pushed and closed
  the enclosing construct one `end` early. In a `.rake` file every task
  after the conditional lost its namespace prefix (wrong identifiers, a
  public contract); in `SourceNesting` a sibling class after the
  conditional lost its qualification (absorbed by governed naming for
  conventional paths); in the factory parser the enclosing factory
  completed early and attributes after the conditional were dropped.
  `if`/`unless` now also count directly after an assignment operator
  (`value = if x`, `@memo ||= unless y`), still excluding trailing
  modifiers and self-balancing one-liners, in all three copies of the
  rule (`RakeTaskExtractor`, `SourceNesting` — which
  `StateMachineExtractor` shares — and `FactoryExtractor`);
  `SemanticChunker` already counted assignment position. Surfaced by the
  v2 downstream validation after the comment/string neutralization fix
  removed a compensating miscount.

- **An alias can no longer name a protected output header (CON-1).**
  `console_query` accepted `select: ["key", "value", "id AS value"]`; the
  duplicate header made the positional redactor mask the aliased cell and
  return the real EAV secret in cleartext (`id AS key` disarmed masking
  entirely). A fourth select refusal now rejects any `AS` alias whose name
  collides with a `console_redacted_columns` or `console_redacted_key_values`
  column, case-insensitively. Defense-in-depth: the positional redactor now
  treats a duplicated key or value header as ambiguous and masks every cell
  under a value-named header unconditionally instead of letting a
  last-index-wins lookup pick the shadow. The alias/aggregate refusals also
  compare configured column names case-insensitively (CON-3/R1-6), matching
  the predicate-side refusals. `console_sql` was already immune (its
  reference scan sees the alias token) and is unchanged.
- **`woods:incremental` refuses to run without a baseline index (CORE-2).**
  Against an output directory with no published generation and no dependency
  graph — a failed CI cache restore, a typo'd `WOODS_OUTPUT`, a first run on
  a fresh runner — `extract_changed` computed an empty blast radius over the
  empty graph, dispatched only the diffed paths, and silently published a
  near-empty index as generation 1 that nothing self-heals until a full
  extraction. `prepare_incremental_run` now raises a typed
  `Woods::ExtractionError` naming `woods:extract` (the task exits non-zero);
  the watch daemon keeps its existing missing-generation → full-extraction
  posture, and an embedding caller that already holds a populated in-memory
  graph still runs. `woods:refresh` gets the same guard.
- **Per-path prune skips by (identifier, type), not bare identifier
  (CORE-1).** Two dispatch rules can claim one path (`app/policies` is
  claimed by the policies and pundit_policies rules) and mint the same
  identifier for different unit types; when an edit made one of them stop
  producing, the surviving identifier shielded the stale sibling-type node
  from the prune — a permanent full/incremental divergence. The #225 typed
  discipline now covers `prune_path_leftovers` too.

- Trailing `#` comments no longer steer `SourceNesting`'s depth tracking. A comment ending in the
  word "end" (`module Api # rename at the end`) made the wrapper look self-terminated and dropped
  the namespace from the identifier; a comment containing `do`/`for` opened a phantom frame that
  swallowed a real `end` and leaked a closed wrapper onto a later top-level class (EXTA-1).
- `SourceNesting` keeps non-ASCII constant names whole (`class Café` was captured as `Caf`) and
  skips declarations inside `=begin`/`=end` block comments (EXTA-14).
- `RakeTaskExtractor` no longer counts block keywords found in comments, string literals, or
  heredoc bodies. A `# do not touch production` inside a task inflated depth with no matching
  `end`, so later namespaces inherited a stale prefix (`other:third` indexed as
  `cleanup:other:third`) and a task swallowed the next one's lines; a heredoc line reading
  `end of the road` truncated a task body and lost its dependency edges (EXTB-1).
- `FactoryExtractor` no longer reads block keywords inside attribute strings. Two of them in one
  factory (`title { "things to do" }`, `note { "walk for a while" }`) left the factory unclosed at
  EOF and the unit was dropped from the index entirely (EXTB-2).
- `SemanticChunker`'s line-depth heuristic no longer treats `=begin`/`=end` as a block opener. Each
  block comment added a permanent +1 to the depth count, so the enclosing method never closed and
  every later method was appended to its chunk (STO-3).
- A blockless AASM/`state_machines` `event :noop` is emitted immediately instead of being replaced
  unseen by the next event, and event depth is clamped at zero so an unbalanced `end` can no longer
  disable parsing for every event that follows (EXTB-17).
- Service, job/worker, and mailer dependency edges keep their namespace. Since G-1 a namespaced
  unit's identifier is fully qualified, so `Billing::ChargeService.call` recorded an edge to
  `ChargeService` — matching no node, invisible to `dependents`, PageRank, and the incremental
  blast radius (EXTA-2).
- One shared enqueue pattern is now used by the dependency scanner, `JobExtractor`, and
  `CallbackAnalyzer`, so all three agree: Sidekiq `*Worker` classes and
  `SyncJob.set(wait: …).perform_later` chains produce `:job` edges everywhere (EXTA-4).
- `CallbackAnalyzer` detects `self.col ||=`, `self.col +=` and the other operator-assignment forms
  as column writes — `self.token ||= SecureRandom.uuid` reported none — and no longer reads
  `self.col =~ /re/` as a write (EXTA-6).
- `CallbackAnalyzer` neutralizes comments and string bodies before its regex scans, so
  `logger.info "self.status = pending"` and a commented-out assignment no longer report a column
  write (EXTA-8).
- `EventExtractor` recognizes Wisper's canonical paren form `broadcast(:event, …)`; the
  whitespace-only regex registered no publisher, and with no subscriber naming the event the event
  unit did not exist at all (EXTB-3).
- Quoted namespaced rake dependencies keep their namespace: `task deploy: 'assets:precompile'`
  recorded `precompile` and pointed the edge at a task that does not exist (EXTB-9).
- Whenever commands in single quotes are recognized: `runner 'CleanupJob.perform_later'` yielded
  command type `:unknown`, no job class, and no `:job` edge (EXTB-12).
- Environment-nested schedule YAML unwraps the section for the current `Rails.env` (falling back to
  the first) instead of whichever environment happens to be listed first (EXTB-19).
- `retry_config[:retry_on]` keeps namespaced error classes: `retry_on Net::OpenTimeout, wait: …,
  attempts: …` recorded `Net` and lost both `wait` and `attempts` (EXTA-10).
- A class-discovered job whose source cannot be resolved records a nil `file_path` instead of a
  fabricated `app/jobs/<name>.rb`. The fabricated path entered the graph's `file_map` and the next
  incremental run's safety-net sweep deleted a unit every full extraction emits — the B-070/#171
  GraphQL shape, reproduced for jobs (EXTA-3).
- GraphQL per-field complexity is attributed to the field that declares it; the match crossed
  declarations, so a field with no complexity absorbed the next field's and the real owner lost it
  (EXTB-8).
- Strong-params capture accepts the fluent chain style — `params.require(:post)` with `.permit(…)`
  on the following line, and the fully fluent `params` / `.require` / `.permit` form — which the
  multi-line (M2) fix did not reach (EXTA-5 / R1-2).
- `permitted_params` now lists every top-level key, hash-form keys included, and excludes nested
  leaves: `permit(:title, tags: [], meta: {seo: [:keyword]})` yields `title, tags, meta` where it
  used to yield `title, keyword` (EXTA-12 / R1-3).

- **`unless` no longer inverts every flow document (EXTB-4).** `Prism::UnlessNode`
  shared `convert_prism_if` and landed its body in the *then* slot, so
  `woods:flow`, the precomputed `flows/*.json`, and the MCP flow tools stated the
  opposite of what the code does for every `unless` — including the modifier form.
  The parser now swaps the then/else slots for `unless`, which makes the emitted
  `if <predicate>` reading exact; the parser-gem branch already normalized it that
  way.
- **Call arguments are walkable AST children (EXTB-5).** Arguments were flattened
  to source text, so anything nested in an argument list was invisible to every
  tree walker: `private def hidden; …; end` lost the whole method (no
  `ruby_method` unit, no `extract_method_source`, no dataflow), and `foo(Bar.baz)`
  never produced a `Bar.baz` call site. Argument nodes now become children,
  appended after the receiver; the `arguments` text field is unchanged.
- **Call sites in a block call's receiver chain are recorded (EXTB-16).**
  `User.where(active: true).each { … }` recorded `each` but not `where`, while the
  same chain without a block recorded both. `CallSiteExtractor`'s `:block` branch
  now recurses into the send's own children, matching the non-block path.
- **A predicate-less `case` keeps its first `when` branch (EXTB-15).** The
  predicate slot is now positional (a nil hole when absent), mirroring the L2 fix
  for `:if`. `handle_case`'s `drop(1)` used to consume the first branch and render
  its condition as the literal word "when".
- **`MermaidRenderer#render_dependency_map` renders edges again (EXTB-6).**
  `DependencyGraph#to_h` has emitted `[{target:, via:}]` hashes since the via
  migration; the renderer iterated them as bare targets, so `nodes.key?(hash)` was
  always false and every edge was silently dropped — the committed
  `docs/self-analysis/dependency-map.md` shipped ~2,400 nodes and zero
  dependencies. Edges are normalized through `DependencyGraph.normalize_edges`
  (legacy bare strings still load) and now carry `|via|` labels. The
  `docs/self-analysis/` artifacts are regenerated.
- **`GraphAnalyzer#domain_clusters` is order-free (EXTB-7).** Unnamespaced units
  were assigned to clusters one at a time, each assignment mutating the target
  before the next unit was scored, so a unit whose only connection was *another*
  unnamespaced unit joined a cluster only when that other unit was registered
  first — full and incremental runs register in different orders, so the MCP
  `domain_clusters` tool could answer differently for identical trees. Assignment
  now scores every pending unit against one pre-round membership snapshot and
  applies the round together, iterating to a fixed point within
  `ORPHAN_ASSIGNMENT_ROUNDS`. Closes the residual hole in the #216/B-103
  determinism claim.
- **`pagerank` survives a graph carrying edges for a node-less source
  (EXTB-10).** `from_h` accepts (and `registered_types` relies on) that shape, but
  `pagerank_step` read `scores[src]` for every reverse source and raised
  `NoMethodError: undefined method '*' for nil` out of the incremental PageRank
  refresh. A phantom source now contributes 0.0.
- **`DependencyGraph#to_h` no longer hands out the live edge arrays (EXTB-11).**
  The documented "returns a dup so callers can't pollute the cached hash" was
  shallow: `to_h[:edges][id]` was the very Array `@edges` holds, so appending to it
  changed what `dependencies_of` answered. Edge arrays are copied element-wise,
  and each snapshot is detached from the memo.
- **`change_table` columns are extracted from migrations (EXTB-18).**
  `change_table :orders do |t| t.string :notes end` produced no `columns_added`
  entry and left `orders` out of `tables_affected` (so no `:table_name` model
  edge). `change_table` joins `TABLE_OPERATIONS` and the three block scanners
  accept both openers.
- **STI models sharing a table no longer churn the Notion Columns database
  (EXP-1).** Column pages are titled by *table*, so two models emitted the same
  `users.id` title with a different `Table` relation and a different content hash,
  each run PATCHing the page back — two API calls per shared column, forever, with
  the relation pointing at whichever model synced last. Columns are now grouped by
  physical table before syncing: one page per physical column per run, validations
  unioned, and the `Table` relation lists every owning model's page in a
  deterministic order. The #149 distinct-table behavior is unchanged.
- **Notion rich_text is truncated in UTF-16 code units (EXP-2).** Notion's 2000
  limit counts UTF-16 units, not Ruby characters, so text containing non-BMP
  characters (emoji in a header comment is enough) shipped payloads up to twice
  the limit and the unit failed with `Notion API error 400` on *every* run.
  Truncation now walks whole characters accumulating 1 or 2 units, never splitting
  a surrogate pair.
- **Notion "Last Schema Change" is the migration's date, not the extraction's
  (EXP-3).** `latest_changes` keyed on `extracted_at`, which a full extraction
  re-stamps for every unit — so every table read "changed today" and every Data
  Models page was rewritten to say so. The migration's own `migration_version`
  stamp (`%Y%m%d%H%M%S`, already in the same metadata hash) is preferred;
  `extracted_at` remains the fallback when it is absent or unparseable.
- **Exporters pin the index generation (EXP-5).** `IndexReader` self-refreshes on
  every public accessor when the published generation moves and assigns pinning
  responsibility to direct callers; none of the three exporters pinned, so an
  extraction publishing mid-export produced a mixed-generation export (silently:
  Notion column pages created with no `Table` relation, Obsidian's
  "byte-identical across runs" contract broken, sweep and purge sets computed
  against a mixture). `Notion::Exporter#sync_all`, `Unblocked::Exporter#sync_all`
  and `Obsidian::VaultExporter#export_all` now run inside
  `reader.with_pinned_generation` when the injected reader supports it.
- **The Obsidian stale-note sweep survives glob metacharacters in the vault path
  (EXP-6).** The vault path was interpolated into the glob pattern, so `[`, `]`,
  `{`, `}`, `*` or `?` in a folder name (`my [work] vault`) made `managed_notes`
  match nothing — the sweep saw zero managed notes and deleted nothing, forever.
  The glob now runs with `base:` so the path is never pattern syntax.
- **NameMapper re-checks its hashed candidate and sanitizes Windows device names
  (EXP-9).** The collision-hash suffix was inserted into the taken set without
  being re-checked, so a hash prefix colliding with an existing literal basename
  put two notes at one path (last writer wins, one id lost from the inverse map);
  the digest slice now widens until the basename is free. `CON`, `PRN`, `AUX`,
  `NUL`, `COM1-9` and `LPT1-9` (any case) are prefixed, so a class named `Aux` no
  longer produces a note Windows cannot create.
- **A columns-only Notion configuration syncs its columns (EXP-11).** `sync_all`
  required *both* database ids before running the column sync, so a columns-only
  configuration returned all-zero stats in silence — indistinguishable from
  breakage, and contradicting the documented "the other sync is skipped
  gracefully". The sync now runs with no parent pages (`ColumnMapper` already
  tolerates that) and says on stderr why the `Table` relation is missing.
- **`context_completeness` is no longer recall under a second name (EXP-10).**
  The evaluator passed `expected_units` as both the relevant and the required set,
  so `mean_context_completeness == mean_recall` always and a threshold keyed on it
  silently gated on recall. `QuerySet::Query` gains an optional `required_units`
  annotation (loaded, saved, and validated as a subset of `expected_units`);
  queries without it keep the previous value.
- **`flow_document.rb` and `evaluation/report_generator.rb` load standalone
  (EXTB-13, EXP-8).** Both named `Time#iso8601` (and `FileUtils` in the report
  generator) without requiring them; only a transitive `require "woods"` masked it.
  Missing requires added, with a subprocess smoke spec.

- **`reload` no longer degrades an index that has never run `woods:embed` (MCP-1).**
  A retriever-wired server with no promoted dump used `required: true` against a
  nil dump, so `reload` aborted the transaction, answered `degraded_index`, and
  stamped `bootstrap.reload_failure` into `woods_status` — clearable only by a
  successful reload, which was impossible until an embed ran. Boot hydrates that
  shape with `load_or_empty`; reload now agrees and answers a zero-count success.
  A dump that IS promoted but incomplete still fails closed.
- **`reload` refreshes the reader on every zero-count no-op (MCP-2).**
  `Bootstrapper.reload_stores!`'s early returns (no retriever, no swap target, no
  artifact, durable stores, no promoted dump) skipped `reader.reload!`. On a flat
  (pre-2.0) index the reader never self-refreshes, so `reload` is its only
  freshness path — and precisely there the tool reported `reloaded: true` with the
  retired manifest. Every early return now runs the reader's exclusive reload
  first. Both packaged executables always wire a reloader, so the tool's
  non-reloader fallback was never the path in a shipped process; the spec that
  covered it now exercises the real wiring.
- **A raising pipeline-lock acquire no longer wedges `pipeline_extract` /
  `pipeline_embed` for the life of the process (MCP-3).** On an index directory
  the server cannot write (a read-only Docker mount), `PipelineLock#acquire`
  raises `SystemCallError` instead of returning false. The raise escaped between
  `pipeline_start` and the background hand-off, leaking the in-process in-flight
  flag — every later call answered `already_running` — and reached `ToolContract`
  as a nested `SystemCallError`, which relabeled it `corrupt_artifact` ("An Index
  artifact is unavailable or malformed"), the wrong diagnosis for a permissions
  failure. The window is now owned by one guarded region that answers a typed
  `lock_unwritable` error and releases both the on-disk lock and the in-process
  slot unless the run was handed off.
- **An orphaned task from a producer this host cannot judge now expires (MCP-4).**
  A `working` record whose `producer_identity` names a foreign boot id or pid
  namespace was left alone forever — correct for a cross-machine producer over a
  shared filesystem, wrong for the far more common reading of a boot-id mismatch
  on the same store: this machine rebooted mid-run, so the producer is dead by
  construction and the client polled `working` with no TTL backstop. Foreign
  producers are now believed on age alone, up to
  `Tasks::Store::FOREIGN_PRODUCER_GRACE_SECONDS` (24h from `updated_at`), then
  resolved to `failed`. Younger foreign records are untouched.
- **Bounded staleness under sustained overlapping requests (MCP-5).**
  `IndexReader` only attempted a refresh when a pin arrived at depth 0, so on a
  threaded transport with continuous traffic — several agents against one
  `woods-mcp-http`, the deployment stateless mode exists for — the depth never
  reached zero and a retired generation was served indefinitely, silently. A pin
  arriving after the generation moved while pins are held now registers as a
  refresh waiter: it gates new pin entries (the same way an exclusive reload
  does), waits for the held pins to drain, refreshes, and admits the queue.
  Nested pins and the reads of an already-held pin are exempt, so the drain
  always completes.
- **Store failures inside the retrieval pipeline surface as the typed store
  error (MCP-6).** M8 wrapped the three lookups the Retriever performs itself,
  but the store reads carrying most query traffic happen inside the pipeline
  components (the ranker's and assembler's `find_batch`, every executor store
  call). Those raised raw, so the SDK reported "Internal error calling tool
  codebase_retrieve" or `ToolContract` relabeled an IO-flavored cause as
  `corrupt_artifact`. The pipeline components now read through facades that
  translate any store failure into `Woods::Retriever::StoreError` naming the
  failing store, which `codebase_retrieve` already maps to
  `degraded_index (phase: 'query')`. `build_structural_context` no longer
  swallows a store failure to `nil` — the last swallow-to-empty on the query
  path.
- **A payload directory without its `manifest.json` degrades instead of hanging
  (CORE-4).** The reader's retention-pin loop retried on `ENOENT` by reloading
  the generation; with the pointer unchanged, every iteration took the identical
  path with no sleep and no cap, spinning the request thread at 100% CPU. A
  second consecutive `ENOENT` for the same expected directory now proceeds
  unpinned, matching the flat-index branch.
- **`search` rejects an unknown `fields` value (MCP-9).** `fields: ["sourcecode"]`
  used to return a clean empty result with nothing saying the selector was
  meaningless. The schema now enumerates `identifier`, `metadata`, `source_code`
  and `ToolContract` enforces it.
- **A whitespace-only `OPENAI_API_KEY` is treated as absent on the `woods.json`
  path (R1-5).** The resolver-default path already stripped before deciding; the
  stored-config path did not, so `OPENAI_API_KEY=" "` wired an OpenAI provider
  with a blank key and failed per request instead of raising the one-line
  `MissingCredential` message.

- **Console MCP `console_sql` is validated once, with the host adapter's dialect.**
  The registered tool handler pre-validated with a dialect-blind `SqlValidator.new`
  (the conservative MySQL+PostgreSQL union) before the executor ever ran, so on a
  MySQL host a statement like `WHERE body = 'customer\'s request for update'` was
  rejected as a row-lock clause and the PR-248 dialect-aware acceptance path was
  dead on both real transports. The handler now only builds the request; the
  executor still raises `SqlValidationError` for anything it refuses, so no gate is
  lost. (CON-2)
- **Console audit log redacts before it truncates.** `AuditLogger` cut a >16 KiB
  field at `MAX_FIELD_CHARS` and *then* ran the credential scanner, so a secret
  straddling that boundary was split, no longer matched the scanner's
  word-boundary-anchored patterns, and its cleartext prefix landed in the JSONL.
  Redaction now runs over the whole value first. `#entries` also reads UTF-8
  explicitly (the truncation notice itself carries a multibyte ellipsis). (CON-5)
- **Unexpected exceptions inside the Console dispatch pipeline render as sanitized
  tool errors.** `DispatchPipeline#call` rescued five known error classes; anything
  else (a renderer `NoMethodError`, an encoding oddity, a handler defect) escaped
  into the `mcp` gem's handling of a raising tool block, which can echo
  `Class: message` to the client. Such failures now answer with the executor's
  sanitized shape — the tool name only, details logged server-side via
  `console.dispatch.unexpected_error` — still routed through the credential scan.
  (prior-audit L9)
- **`exe/woods-console` leases a database connection per request.** The stdio
  server passed `SafeContext.new(connection: ActiveRecord::Base.connection)`,
  pinning one connection for the process lifetime, so every tool call failed after
  a failover or a `wait_timeout` recycle until the client restarted. It now passes
  `pool:`, matching the HTTP path. (prior-audit L10)
- **Console executor error text is credential-scanned before the `Rails.logger`
  write.** The client response for an unexpected execution error was already
  sanitized to the class name, but the log line carried the adapter's own message —
  and PG/Mysql2 errors embed the rejected SQL and constraint literals, so a secret
  in a WHERE clause reached the server log unscanned. (prior-audit L11)
- **The missing-Console-token boot warning names the transport it applies to.**
  "Console MCP requests will be refused (401) until one is set" has no transport
  qualifier, but the 401 belongs to the HTTP stack; the stdio transport neither
  sends nor consumes a bearer token. The warning now says so, and that a stdio-only
  setup still works. The production raise is unchanged. (prior-audit G-3)
- **Four more Woods JSONL/JSON readers no longer depend on the process locale.**
  `Feedback::Store#all_entries`, `SessionTracer::FileStore` (history append, read,
  and the legacy-file merge), and `Evaluation::QuerySet.load`/`#save` used bare
  reads, so under `LANG=C` the first non-ASCII entry raised
  `Encoding::CompatibilityError` and — because the poison line stays on disk while
  writes keep succeeding — permanently took down `retrieval_explain`,
  `retrieval_suggest`, GapDetector, and the `session_trace` MCP tool. All read
  UTF-8 explicitly now, per the `AtomicFile.read` contract. (INF-3, R1-1, EXP-7)
- **`woods:embed`, `woods:embed_incremental` and `woods:notion_sync` exit 1 when
  they report errors.** They printed `Errors: N` and exited 0, so a revoked API
  key, a full vector store, or a Notion 401 on every page left CI green while the
  embedding index or the Notion database went stale. They now fail like their
  siblings `woods:unblocked_sync` and `woods:obsidian`. (INF-4 / EXP-4)
- **A missing `git` binary is a decision, not a crash, in `woods:incremental`.**
  `Errno::ENOENT` out of `Open3.capture3` killed the task with a backtrace before
  the tail-M1 decision matrix ran, so a daemon-covered tree that should have stood
  down failed its hook instead. The helper now returns the same `[nil, failure]`
  shape with `git unavailable: …`. (INF-12)
- **`woods/session_tracer/redis_store` loaded standalone raises the documented
  error.** Without `lib/woods.rb` loaded first, the missing-redis-gem guard raised
  `NameError: uninitialized constant …SessionTracerError` instead of the actionable
  "add `gem \"redis\"`" message. (INF-8)
- **`woods/feedback/store` requires `time`.** `Time#iso8601` only exists after
  `require 'time'`; in the MCP server process unrelated requires masked it, so a
  narrow entry point got a `NoMethodError` from `record_rating`. (INF-9)

- **STO-1**: A genuine pre-rename `codebase_index` database no longer wedges `Db::Migrator#migrate!` permanently. The legacy gem recorded applied versions in `codebase_index_schema_migrations`, which nothing renamed, so `ensure_table!` created an empty ledger, 001-005 re-ran against a live legacy database and 006's `ALTER TABLE codebase_units RENAME TO woods_units` then failed against the table 001 had just created — and failed identically on every later run. `SchemaVersion#ensure_table!` now adopts the legacy ledger first (guarded, idempotent; when both tables exist the `woods_` one wins and the legacy table is left in place with a warning). The spec fixture that recorded legacy versions in a table the legacy gem never had is corrected.
- **STO-2**: Durable-store reconciliation no longer deletes non-Woods Qdrant points. A collection shared with another writer had every foreign point read as "vanished" on each `woods:embed`, and silently deleted whenever the vanished fraction stayed under the 30% purge guard. `Qdrant#each_id` now skips points with no `woods_identifier` payload (they are unattributable to Woods), and `Indexer#vanished_durable_identifiers` additionally ignores ids shaped like a canonical UUID or a native integer point id — shapes Woods never mints as an identifier.
- **STO-4**: `Snapshotter::Metadata` raises the typed `Woods::MCP::UnsupportedArtifact` for a truncated or malformed `metadata.msgpack` and for a header missing or mistyping `schema_version`/`record_count`, instead of a raw `EOFError`/`NoMethodError`. Mirrors the M3/M10 guards the Vector twin already carried.
- **STO-5**: `woods/storage/qdrant`, `woods/resilience/circuit_breaker` and `woods/cache/cache_middleware` load in isolation again. The first two were missing the repo's `class Error < StandardError; end unless defined?` shim; the third included `Embedding::Provider::Interface` without requiring it. `spec/load_order_spec.rb` grew a require-in-isolation sweep over the storage/cache/embedding entry files.
- **STO-6**: `Builder` no longer crashes with `NoMethodError` when an injected embedding provider implements only `#embed`/`#embed_batch` and a durable vector store is configured with an explicit `vector_store_options[:dimensions]`. `vector_dimensions` is now probed like `safe_max_input_tokens` (`respond_to?` plus `rescue NotImplementedError`), which makes the documented "built without an embedding provider" fallback reachable.
- **STO-8**: `MetadataStore::InMemory` and `MetadataStore::SQLite` agree on non-string values. InMemory now normalises stored metadata through the same JSON round-trip SQLite performs (symbol keys *and* values become strings, all the way down) and builds field-scoped search haystacks the way `json_extract` does, instead of leaking Ruby `Hash#to_s` syntax such as `=>` into the haystack. The shared "hardened search" examples grew hash/array-valued field queries and value round-trips; the spec that pinned InMemory's divergent symbol round-trip under a parity title is flipped.
- **STO-9**: `MetadataStore::SQLite#store` rejects a blank `type` (`''` or whitespace) as well as a missing one — it fabricated exactly the empty type column L22 was fixed to prevent.
- **STO-11**: The Indexer's prune guards use the `implements_own?` ownership check rather than `respond_to?(:delete)`, which was always true because `VectorStore::Interface` defines `#delete` as a raising stub (B-108). `reconcilable?` now requires an own `#delete` too, so an adapter that can be enumerated but not deleted from completes the run instead of raising `NotImplementedError` mid-sweep.
- **STO-13**: `Util::UUID5.name_bytes` hashes an `ASCII-8BIT`-tagged name by its bytes instead of raising `Encoding::UndefinedConversionError` on high bytes. BINARY is "already bytes", not an encoding to transcode from — the method's own contract.
- **STO-15**: The OpenAI provider's in-adapter retry rescues `Net::ReadTimeout`, matching Ollama. `Net::ReadTimeout` descends from `Timeout::Error`, not `IOError`, so a read timeout escaped both the retry and the `RequestError` typing.
- **INF-1**: The watch daemon's polling fallback rebuilds the watcher with `ignored: ignored_directories`. Dropping it re-armed the output-directory feedback loop for any `WOODS_OUTPUT` under the root but outside the default ignore set — a daemon that never idles and re-extracts forever, on precisely the path a large tree reaches when listen cannot start.
- **INF-2**: Carried-forward work is retried on its own thread rather than inline on the heartbeat thread. A retried storm used to starve the `PipelineLock` touch and the status re-stamp for its whole duration: past `LOCK_STALE_TIMEOUT` (600 s) a waiting writer retires the live lock (the two-writer clobber the lock exists to prevent), and past `Status::STALE_AFTER` (900 s) `woods:incremental` stops standing down. `drain`'s `try_lock` still bounds it to one drain at a time.
- **INF-7**: `PipelineLock#acquire` unlinks the lock file it just created if the write fails (a full or read-only disk). The 0-byte remnant was fresh, unparseable (`:unknown` ownership for everyone) and never released, blocking every writer for the whole stale window — the artifact `#touch` was already fixed never to create.
- **INF-10**: The daemon's startup watermark treats a generation whose payload directory no longer resolves as no index at all, so the existing no-watermark → storm → full-extraction path recovers a gutted index. Previously the surviving marker read as "index is current at startup" while every reader resolved to a rootward fallback holding nothing.
- **INF-11**: `Daemon#release_claim` verifies ownership before deleting the startup claim, mirroring `reclaim_if_stale`'s snapshot-compare and `PipelineLock#release`. A daemon whose claim had been replaced deleted its *successor's* live claim at shutdown, letting a third starter in while the successor ran.
- **CORE-6**: `Generation#payload_dir` bounds the payload pointer with a `realpath` comparison against the index root, mirroring `IndexArtifact#validate_dump_dir!` (B-134). `expand_path` is textual, so a symlink planted inside `payloads/` and pointing outside the index passed the check and every payload reader followed it. Flat-index, missing-directory and textual-escape fallbacks are unchanged.
- **Gem-owned classes keep their real source path instead of a synthesized
  app path.** `resolve_source_location` accepted only app-owned locations and
  otherwise returned the caller's convention fallback, so an engine model such
  as `ActiveStorage::Blob` indexed at `app/models/active_storage/blob.rb`, a
  file that does not exist, with no class body in its source and a
  `woods:validate` warning telling the operator to re-run extraction for a
  path no extraction could produce. When nothing in the app defines the class
  and its definition site exists on disk, that site is used. It stays absolute
  through path normalization, `woods:validate` reports it as gem-owned, and git
  enrichment skips paths outside `Rails.root` (git rejects a whole `log`
  invocation when any pathspec is outside the repository) as well as vendored
  `vendor/` and `node_modules/` paths under it (a bundle vendored inside the
  app root is gitignored, so asking git about it is wasted work). Applies to every
  class-based extractor sharing the helper: models, controllers, mailers, jobs,
  serializers.

- **Incremental runs no longer duplicate a class-discovered job under its
  enclosing class's identifier.** A job nested inside a non-job file (`class
  Billing::Invoicing::Reconciler; class RefreshJob < ApplicationJob`) is found
  on the full path by the `ApplicationJob` descendant walk, with the model
  file as its `file_path`. Blast-radius re-extraction only knew the unit's
  type, took the file-based entry point, and Zeitwerk-governed naming then
  correctly named the *file* for its outer constant — registering a second
  `job` unit under the PORO's identifier that no full extraction emits. The
  duplicate flipped the graph node's type, added a false `variants` entry,
  and made `woods:incremental` and `woods:extract` disagree about the same
  tree until the next full run. `Extractor#re_extracted_units` now falls back
  to the class-based entry point when the file does not reproduce the unit,
  and only for a class the extractor's own discovery would return
  (`JobExtractor#discoverable_classes`). The booted equivalence lane pins the
  shape with a nested-job fixture in `spec/dummy`.

- **Concerns join the Zeitwerk-governed naming contract.** `ConcernExtractor`
  was the one extractor still naming from the outer-module chain alone, which
  stops at the first non-module line. A concern under a mid-path `concerns/`
  segment (a real namespace, not an autoload root) with a one-line `class
  SomeError < StandardError; end` declared above it indexed as the wrapper
  (`Outer::Mid::Inner`) instead of `Outer::Mid::Inner::Concerns::Leaf`. The
  governed name is tried first; the module-chain scan remains the fallback.

- **The missing-token console warning names the transport it applies to.**
  It claimed every Console MCP request would be refused with 401, but only
  the HTTP transport carries the bearer check; an stdio console server lists
  and executes every Tier 1 tool without a token. The warning now says HTTP
  requests will be refused, that stdio does not check the token, and that
  production boot will raise.

- **`woods:validate` no longer tells you to re-run extraction for gem-owned
  paths.** Engine models and framework sources carry absolute paths outside
  the application tree, so under a different install prefix they resolve
  nowhere by design and re-extraction cannot change that. They now get their
  own warning without the no-op remedy; app-tree paths keep the original one.

- **Metadata searches with `fields: []` now return an empty result on every
  backend (B-133).** The SQLite adapter previously emitted an incomplete
  `WHERE` clause and exposed a raw `SQLite3::SQLException`; adapters now stop
  before touching their backing store when no fields are searchable.

- **Snapshot dump writers reject symlink escapes before writing (B-134).**
  Vector dumps, metadata dumps, and promotion now share the same realpath-aware
  `dumps_root` boundary check. A legitimate symlinked alias of the artifact
  root remains supported, while a child symlink targeting another directory
  cannot receive snapshot files.

- **Corrupt JSON temporal snapshots are consistently treated as absent
  (B-135).** Direct `find` now follows the existing list/history posture by
  warning and returning `nil`; `diff` warns and returns an empty result when a
  requested snapshot is truncated, rather than leaking `JSON::ParserError`.

- **Payload retention preserves generations pinned by readers in other
  processes.** `IndexReader#with_pinned_generation` previously coordinated
  only threads sharing one reader object. A long MCP request could remain on
  generation N while three quick extraction publishes advanced retention far
  enough to delete `payloads/gen-N/`; an artifact first opened later in the
  request then failed with `ENOENT`. Pinned readers now hold a shared advisory
  lock on that generation's manifest, and retention skips any payload whose
  manifest cannot immediately take the exclusive lock. The operating system
  releases the lock on normal exit or a crash, and a later publish reclaims
  the skipped payload.

- **One-shot extraction tasks fail when their generation marker cannot be
  published.** `woods:extract`, `woods:incremental`, `woods:refresh`, and the
  `woods:extract_framework` compatibility task no longer print success and
  exit 0 after writing a payload that readers cannot reach. They now raise a
  typed `Woods::ExtractionError` while the previous generation stays active.
  The resident watch daemon keeps its existing recoverable behavior: it
  reports degraded and carries the paths into a later cycle.

- **`woods:watch_status` resolves its conventional index beside the active
  Rakefile, not the caller's current directory.** Cheap hook checks still do
  not boot Rails, but `rake -f /app/Rakefile woods:watch_status` now reads
  `/app/tmp/woods/watch_status.json` even when a worktree manager launches it
  elsewhere. `WOODS_OUTPUT` continues to override the conventional path.

- **`console_sql` rejects `INSERT`, `UPDATE`, and `DELETE` written as bare
  keywords mid-statement.** The forbidden-body keyword scan anchored every
  keyword to statement-leader positions only (start of the SQL, or after
  `;`/a comment boundary), so a statement like `SELECT 1 UPDATE posts SET
  status = 10` passed validation and failed as an adapter-level syntax error
  instead of a typed refusal. Those three keywords are reserved words on every
  supported backend and can never be bare identifiers, so the validator now
  also rejects them as bare tokens anywhere in the noise-stripped statement
  body. `MERGE` is deliberately excluded from that scan: SQLite permits an
  unquoted `merge` column, so body-level MERGE scanning would reject ordinary
  selects like `SELECT merge FROM posts`; MERGE statements remain covered by
  the allowed-prefix rule and the WITH-attached-DML check. Literal content
  never triggers (`SELECT 'update' AS word`, `WHERE title = 'UPDATE me'` stay
  accepted), identifier-shaped column names stay accepted (`updated_at`,
  `last_update`, `merge`), and row-lock clauses keep their dedicated earlier
  check, so `SELECT 1 FOR UPDATE` still reports the lock-clause message.
  Non-DML keywords that are plausible column names (`do`, `lock`, `release`)
  keep the leader-anchored rule unchanged.

- **`console_query` placeholder scopes resolve table-qualified columns
  case-insensitively, exactly like the public path.** A `["posts.status = ?",
  10]` scope passed the public schema but was refused at execution with
  `Unknown table 'posts'. Cannot validate qualified column 'posts.status'.`
  whenever the executor's ModelValidator had no model-to-table mapping to
  resolve the qualifier, and a case variant (`["Posts.status = ?", 10]`) was
  refused even with the mapping. The query scope path now resolves a
  `table.column` reference whose table matches the queried model's own table
  (case-insensitively, matching unquoted SQL identifier semantics) against
  that model's own columns, so own-table qualification behaves exactly like
  the bare-column form. Redaction stays strict: a redacted column referenced
  through any case variant (`Users.Password_Digest = ?`, `Orders.Amount = ?`,
  bare `AMOUNT`) refuses with the typed redaction message — the refusal now
  runs before column resolution and matches column names case-insensitively —
  and any other qualified table still resolves through the fail-closed
  table-column check.

- **The Index MCP `reload` tool no longer reports an empty success when the promoted dump's
  store configuration diverges from the live server (M2).** The live retriever was in-memory
  and the captured dump was complete and valid, but when the dump's embedded `woods.json`
  named a store type the live target cannot refresh (a re-embed ran with pgvector or Qdrant
  configured and promoted over the dump the server hydrated from), the reload-time resolver
  adopted the dump's store types, every candidate builder returned nil, and the tool answered
  `reloaded: true` with zero counts while nothing was swapped and no degraded condition was
  recorded. That divergence is now a degraded reload: the `reload` tool responds with the
  reload-phase `degraded_index` error naming both store types and the honest state (nothing
  was swapped, the previous generation is still served), and the condition surfaces additively
  through `woods_status` (`bootstrap.reload_failure`). A genuine empty dump still reloads
  successfully with zero counts.

- **Vector dump hydration fails closed on a truncated or mismatched `vectors.idx` (M3).** The
  idx parser read each record's length, id, and offset with no end-of-file guard: a dump
  truncated mid-record hydrated a garbage short id silently, an idx holding more records than
  the float blob crashed hydration with a bare `NoMethodError`, and an idx holding fewer
  silently hydrated fewer vectors than the dump header claims. Parsing now raises the same
  typed `UnsupportedArtifact` the bin side raises for a truncated float payload when a record
  would read past EOF, and the idx record count is cross-checked against the header's
  `vector_count` after parsing, naming both counts and prompting a re-run of `woods:embed` on
  mismatch.

- **Best-effort Git provenance and file-history probes are now quiet and rooted
  at the extracted application.** Expected failures in source copies without a
  `.git` directory no longer emit `fatal: not a git repository` on stderr, and
  extraction launched from another checkout can no longer attach that
  checkout's branch or file history to the Rails application.

- **Reloading the Index MCP server no longer opens an empty-store window, and a
  failed reload no longer leaves a misaligned index (M7).** The `reload` tool
  refreshed the live in-memory vector and metadata stores with `clear!` followed by
  `bulk_load`, so a concurrent `codebase_retrieve` could search an empty or
  half-loaded store (and the reader's caches were reloaded even when store
  hydration failed, pairing one generation's JSON index with another's vectors).
  The reload is now a transaction: candidate stores are built off-side against one
  captured generation marker and one captured promoted-dump identity, reading
  exclusively from those captured locations (config from the captured dump's
  embedded snapshot, vector/metadata from the captured dump directory, the graph
  from the captured payload), so a concurrent promotion can never mix vector and
  metadata halves from two dumps. Any candidate failure leaves the previous fully
  aligned generation untouched — the old retriever keeps answering and a distinct
  reload-phase `degraded_index` condition (with `phase: 'reload'` naming the
  generation still being served) is reported on the `reload` tool response and
  additively through `woods_status` (`bootstrap.reload_failure`), without flipping
  the boot degraded state. The commit acquires the same on-disk extraction
  PipelineLock every writer uses before rechecking both identities, so a writer
  cannot publish between the recheck and the one-assignment store-bundle swap; a
  promoted dump missing any required vector or metadata component also fails
  closed without replacing the healthy live bundle. Because the reload transaction
  takes the shared on-disk writer lock, the MCP process needs write access to the
  index directory when using `reload`. A
  generation movement fails the attempt with `ReloadGenerationMoved` and a
  promoted-dump movement (an embed promotes without bumping the generation file)
  with `ReloadDumpMoved` — the next `reload` is the recovery path. A successful
  reload clears the condition.

- **Incremental extraction no longer misses a class-based unit whose file
  moved with its constant unchanged (M1).** Moving `app/models/tag.rb` to
  `app/services/tag.rb` without renaming `Tag` pruned the model for the
  vanished old path, and the second reconciliation pass refused to re-add
  it, so one generation served an index with the unit missing until the
  next run. The pass now re-adds pruned class-based identifiers the active
  Zeitwerk loader still governs a changed file for — the constant path
  `cpath_expected_at` derives (its inflector, ignores, and root namespaces
  decide), gated on the file declaring it; a loader non-claim is
  authoritative, so an unmanaged path re-adds nothing. Another namespace's
  same-named file and a file that only mentions the class in a comment or
  string literal resurrect nothing; deletions (including deletions batched
  with unrelated additions) stay pruned exactly as before.
- **Incremental runs now refresh the flow artifact family, and both paths
  fail closed (M3).** With `precompute_flows` enabled, a controller
  re-extracted incrementally lost `metadata[:flow_paths]`,
  `flow_index.json` kept describing pre-change routes, and `flows/`
  documents for deleted or renamed controllers persisted across every
  generation. Incremental runs now recompute the run's controller delta,
  carry untouched controllers' entries forward, and sweep `flows/`
  documents nothing references through a dedicated flow-artifact sweep
  (separate from the unit sweep). Full and incremental extractions of the
  same tree produce equivalent flow artifacts. A failure anywhere in the
  family on either path — assembly, index write, annotation rewrite, or
  sweep — now aborts before the generation publish, so a partial flow
  index, stale prior flow artifacts alongside a new graph, or
  half-rewritten annotations can never be published; the preceding
  generation stays resolved and readable.
- **`woods:validate` no longer fails every flow-enabled index (G-2).** The
  validator treated `flows/` as a unit-type directory and demanded
  `_index.json` from it, so any index published with flow precomputation
  on reported "Missing _index.json in flows/". Type directories are now
  bounded by a shared allowlist derived from `Extractor::EXTRACTORS`, and
  the flow family is validated by its own rule: `flow_index.json` must
  parse and every entry must point at a flow document that exists and
  parses, with missing or malformed artifacts reported accurately.
- **Multi-line `strong params` declarations are captured (M2).** The
  `permit(...)`/`expect(...)` capture regexes could not cross newlines, so
  the common multi-line style produced an empty `metadata[:permitted_params]`.
- **A half-loaded model no longer aborts the models phase (L1).**
  `ModelExtractor.discoverable_classes` called `abstract_class?` unguarded;
  a descendant that raises on it (possible under the NameError fallback)
  escaped the scan and failed the whole extraction. The call is guarded the
  same way `ModelNameCache` already guarded its twin, keeping the class and
  letting per-class extraction handle failures.
- **`if nil` no longer misattributes conditional branches in flow analysis
  (L2).** The AST normalized `if` children with a `compact` that dropped a
  literal `nil` condition, so the else body landed in `then_ops`. `if`
  children are positional now; missing slots stay nil.
- **A hydration failure at boot no longer reports `:hydrated` over empty stores (M6).**
  A corrupt or unreadable dump left the in-memory vector/metadata stores empty behind
  only a stderr warning while `woods_status` reported a healthy `:hydrated` — a server
  that answered everything with nothing. The boot status is now derived from store
  health (`:degraded` plus a per-store `hydration_failures` report), and
  `codebase_retrieve` answers with a typed `degraded_index` error naming the affected
  stores instead of a clean empty result. Graph hydration reads through the
  encoding-safe atomic-file path, so a non-ASCII index stays healthy under `LANG=C`.
- **A metadata-store failure no longer produces misleading retrieval answers (M8).**
  Store errors were swallowed at three call sites: `types:` queries reported `:absent`
  for types that exist, the rank-within-type fallback short-circuited to empty, and
  exclusion filtering silently no-op'd. All store accesses now raise the shared
  `Woods::Retriever::StoreError`, which `codebase_retrieve` maps to the same typed
  degraded metadata instead of raising through the tool boundary.
- **A set-but-empty `OPENAI_API_KEY` behaves as absent (M9).** The truthiness check
  wired the OpenAI provider with a blank key, skipped the Ollama fallback a missing key
  gets, and then crashed boot with a raw backtrace. Blank keys now fall through to the
  Ollama probe (pattern-only when nothing is usable), and both executables catch
  `Woods::ConfigurationError` in their bootstrap rescue so an unusable embedding
  configuration prints the one-line operator message.
- **A non-`SystemCallError` guard failure no longer leaks the pipeline lock (L6).**
  `pipeline_extract`/`pipeline_embed` released the on-disk lock only for
  `SystemCallError`/`IOError` from the task-durability guard; any other raise blocked
  every later writer until the stale window expired. The release is now `ensure`-based
  for every pre-handoff exit path.
- **"find who calls X" routes to graph tracing (L8).** The query classifier's
  first-match ordering sent mixed locate/trace queries to keyword location handling;
  the `:trace` intent pattern now runs before `:locate`.

- **`woods_status` no longer reports a stale registry version alongside a newer
  install.** When the installed gem is ahead of RubyGems (for example while
  testing an unreleased release), `server.update.latest_version` now reports the
  newest known version — the installed one — instead of the raw published
  version, so the payload no longer pairs `current_version: 2.0.0` with
  `latest_version: 1.6.0` and `update_available: false`. `update_available`
  semantics and all key names are unchanged.
- A wrong-dimension query vector now raises the typed `Woods::Error` before the
  request leaves the process on both the pgvector and Qdrant search paths
  (previously a server-side `PG::DataException` or Qdrant 400).
- An OpenAI embedding request whose one retry also fails now raises the typed
  `RequestError` (as Ollama already did) instead of leaking a raw
  `Errno::ECONNRESET`. Persistent HTTP connections dropped on transport errors
  are closed promptly instead of waiting for GC.

- **A truncated vector dump now refuses to load instead of corrupting search (M10).**
  `vectors.bin` with a valid header but a short float payload used to unpack with nil
  padding: the nil-floated vectors loaded into the live store, crashed search with
  `TypeError`, and re-published as zeros on the next dump. Loading now raises
  `Woods::MCP::UnsupportedArtifact` pointing at the file; the remedy is a re-run of
  `woods:embed`.
- **Every atomic dump write now fsyncs its directory (M11).** The vector and metadata
  snapshotters and the index artifact writer skipped the containing-directory fsync
  `AtomicFile` performs, so a crash after the rename could leave a directory entry that
  a reboot drops — a "complete" generation that vanishes. The class contract that the
  dump directory is fully fsynced before the `latest` pointer flips now holds on every
  write path.
- **File permissions are explicit per artifact (O1).** `AtomicFile.write` takes a `mode:`
  parameter defaulting to the restrictive 0600 Tempfile already used. The one artifact
  with a cross-boundary consumer — the watch daemon's `watch_status.json`, read by
  host-side hooks through a bind mount — is written 0644 by design.
- **A second writer on the metadata SQLite database no longer raises
  `SQLite3::BusyException` immediately (O2).** The connection now sets a busy timeout at
  open and retries a contended write a bounded number of times, mirroring the temporal
  snapshot store.
- **Re-capturing an unchanged HEAD computes diff stats against real history (L20).**
  Both temporal stores resolved "previous" to the snapshot being captured, so the
  re-capture diffed against itself and zeroed every stat. Previous now excludes the SHA
  being captured.
- **Storing metadata without a type key raises instead of writing an empty type (L22).**
  The SQLite metadata adapter coerced an absent key to `""` in the column that backs
  `find_by_type`; it now raises `ArgumentError`.

- **Select aliasing no longer defeats console redaction.** `console_query` accepted
  `select: ["password_digest AS note"]`; the positional redactor masks by output
  header name, so the aliased column returned plaintext. Three select shapes are
  now refused: an alias over a `console_redacted_columns` column, an aggregate over
  one (aliased or bare), and an alias over either column of a
  `console_redacted_key_values` pair. Direct, unaliased selection of a redacted
  column is unchanged and stays masked. Aggregates over either column of a
  `console_redacted_key_values` pair are also refused: an aggregate such as
  `MAX(amount)` over the rows a sensitive key selects reads the redacted EAV value
  itself. Selecting an EAV value column without its paired key column is refused
  as well — the positional rule needs both headers, so a lone value column
  returned plaintext.
- **`console_query`'s having no longer leaks protected values.** `having` accepted
  aggregates over redacted or EAV-protected columns (`MAX(amount) > ?`) and bare
  predicates on redacted columns or EAV value columns; repeated guesses revealed
  the protected value from whether a row was returned. The same protected-column
  refusal used for `select` aggregates now runs on the having template and hash
  keys before any query executes. Structured scope predicates now apply the same
  rule to redacted columns and EAV value columns while preserving EAV key-column
  predicates.
- **Tier 1 and raw-SQL redaction shapes now fail closed.** `console_sample`,
  `console_find`, `console_pluck`, and `console_recent` refuse an EAV value column
  unless its paired key column is selected too; `console_aggregate` refuses either
  EAV pair column. Structured order/group inputs and legacy multi-bind scope arrays
  now apply the protected-predicate guard. `console_sql` accepts a protected
  identifier only as a direct, unaliased outer select column; aliases, aggregates,
  predicates, CTE shapes, and unpaired EAV values are rejected before execution.
- **A writable CTE past the first WITH entry no longer validates.** The writable-CTE
  check anchored its match to the statement leader, so
  `WITH a AS (SELECT 1), b AS (DELETE FROM users RETURNING *) SELECT * FROM b`
  passed validation and PostgreSQL executed the DELETE. Every `AS (...)` body in
  the statement is now inspected. A CTE list attached to top-level DML
  (`WITH a AS (SELECT 1) DELETE FROM users RETURNING *`) is also rejected; DELETE
  and UPDATE previously validated because the statement prefix is WITH and neither
  keyword is a body keyword (only the INSERT variant tripped a check, incidentally
  via INTO).
- **Row-lock clauses are rejected.** `SELECT ... FOR UPDATE`, `FOR NO KEY UPDATE`,
  `FOR SHARE`, `FOR KEY SHARE` (with `NOWAIT`/`SKIP LOCKED`), and MySQL
  `LOCK IN SHARE MODE` validated as reads but took live row locks for the duration
  of the rolled-back transaction. The check is adapter-aware: `console_sql`
  validates with the active adapter's dialect (MySQL and PostgreSQL quote/comment
  grammars differ; MySQL double-quoted strings/backtick identifiers and PostgreSQL
  quoted identifiers/E-strings are tracked faithfully), while scanning
  both normalizations when the adapter is unknown, and every view is checked under
  both MySQL executable-comment (`/*!...*/`) semantics — `#` comments and
  version-guarded comments can no longer split a lock clause apart.

- **Index MCP reads no longer break under a C/US-ASCII host locale.** The
  Index Server read manifest.json, per-type `_index.json` files, and
  SUMMARY.md with bare `Pathname#read`, which tags the bytes with the host's
  default external encoding. Under a C locale that tag is US-ASCII, so any
  non-ASCII content in an index artifact (a branch like `feature/café`, a
  unit identifier, summary prose) made `JSON.parse` raise
  `Encoding::InvalidByteSequenceError`, surfacing search, lookup,
  dependencies, dependents, framework, and recent_changes results as
  misleading `corrupt_artifact` errors and degrading structure and
  `woods_status`. All `IndexReader` artifact reads now go through one
  UTF-8-forcing binary read (the mode unit loading already used), so an
  index is read correctly regardless of host locale. No re-index needed.

- **Console redaction-oracle refusals now fire on the real transports.**
  `Server.build_embedded` handed the executor the transport-provided
  SafeContext (connection/pool, statement timeout, rolled-back transaction)
  while building a separate, render-only SafeContext for the configured
  `console_redacted_columns`/`console_redacted_key_values`. The executor-side
  refusals (redacted scope/filter keys, find locators, order keys, aggregates
  and aliases over protected columns, unpaired EAV value selects, protected
  raw-SQL usage) all read the executor's context, so on the
  `exe/woods-console` and RackMiddleware wiring every one of them was dead: a
  comparison, aggregate, sort, or unpaired-EAV read executed against the
  database and returned plaintext before render-side redaction ever ran.
  `build_embedded` now derives a single policy-complete SafeContext from the
  transport context (`SafeContext#with_redaction_policy`), preserving its
  pool, timeout, and rolled-back transaction while applying the configured
  policy, and passes that one context to both the executor and the response
  renderer. The policy comes from the kwargs when supplied and otherwise from
  the lists the supplied context itself carries — a context that carries its
  own redaction lists now renders through the same policy-complete context
  instead of losing its renderer. When redaction is effectively configured
  but the supplied context cannot derive a policy-complete context,
  construction fails closed with a `ConfigurationError` rather than leaving
  the renderer disabled. Render-side masking behavior is unchanged.

- **TableGate catches blocked tables hidden in MySQL executable comments at
  FROM, JOIN, and subquery lead position.** The noise stripper deliberately
  preserves `/*! ... */` forms (MySQL executes their body), but the scanner's
  FROM/JOIN lead grammars cannot start on a comment marker, so
  `SELECT * FROM /*!authorizations*/`, `SELECT * FROM /*!99999*/
  authorizations`, `users JOIN /*!authorizations*/ a ...`, and
  `FROM (SELECT * FROM /*!authorizations*/) t` surfaced no identifier and the
  blocked table executed. The scanner now scans two additional views of each
  dialect's stripped text — every executable comment replaced by its body,
  and the whole form dropped — mirroring SqlValidator's dual
  executable-comment semantics for lock clauses. The preserved form is still
  scanned, so the post-comma shape keeps working; on PostgreSQL the `/*!`
  form is a syntax error, so extra detections there are over-detection by
  design.

- **A failed wholesale re-run can no longer publish a graph with phantom
  units (M8).** `replace_type_wholesale`'s rescue swallowed every failure.
  A unit's graph node is registered before its JSON is written, the removal
  half deletes the JSON before dropping the graph node, and registration
  itself mutates the graph before it can fail (a malformed dependency raises
  after the node is already inserted) — so a raise in any of those windows
  (a full disk, a serialization error, a malformed unit) left the in-memory
  graph and the payload directory disagreeing, and the run went on to
  publish a generation whose `dependency_graph.json` held nodes with no unit
  file, so `dependencies`/`dependents` reported `found: true` while lookup
  returned nothing. The rescue now re-raises (as `Woods::ExtractionError`)
  once the replacement has begun to register, write, or remove anything —
  the marker is placed before each mutation, so a failure inside one cannot
  slip past it — and the run aborts before publication, leaving the
  previous generation resolved. A failure that landed nothing is still
  swallowed, as before.

- **Incremental runs no longer ship the previous generation's SUMMARY.md
  (M4).** `write_structural_summary` returned early because an incremental
  run holds no units in memory, so the hardlinked summary of the last full
  extraction was served unchanged — its `Units:`/`Chunks:` totals went stale
  the first time a run added or removed a unit. The summary is now derived on
  the incremental path from the same persisted per-type `_index.json` files
  the manifest counts, so the two artifacts agree; the `Generated:` stamp
  still names the moment the summary was written. The equivalence oracle now
  also compares SUMMARY.md's totals against the manifest of the same index,
  so this drift can no longer hide.

- **`woods:incremental` no longer exits 0 over a git range it cannot resolve
  (M1).** The diff helper discarded git's exit status, so an unresolvable
  range — a GitLab zero-SHA, an unfetched GitHub base ref, garbage — read as
  "no relevant files changed" and the task exited 0 while the sync never ran;
  the degraded-daemon extract-anyway branch was unreachable. The helper now
  carries the failure out and the task decides in order: a resolvable range
  behaves as before; a failed range stands down with a printed reason (exit
  0) only when a running watch daemon maintains the index, and otherwise
  fails with an actionable error naming the range (exit 1, like the
  lock-timeout abort). The diff is also rooted at the extracted application
  (`git -C Rails.root`), consistent with the provenance rooting, so it can no
  longer diff whatever checkout the process happened to start in.
- `TraceEnricher.record` rejects calls without a block before creating a
  TracePoint, preventing an enabled hook from leaking into subsequent execution (#308).

- **The Changed list only names the surface inventory when regenerating it actually moved
  it.** `release:prepare` used to list `.Codex/release-v2/surface-inventory.json`
  unconditionally, even on the ordinary run where nothing in the public surface changed.
- **The release banner no longer links an upgrade guide that does not exist yet.** A major
  version bump past `docs/UPGRADING_TO_2.md`'s own major derived a
  `docs/UPGRADING_TO_<major>.md` link without checking the file exists.
- **Changelog entries merged from a duplicate heading no longer carry a stray blank line.**
  Two occurrences of the same `###` heading in one `## [Unreleased]` cycle folded into a
  release section with a blank line between their bullets, splitting one list into two; they
  now join tight.
- **Release validation names the live-backends CI job as it is called.** The release
  validator required a CI job named `Live backends (pgvector + Qdrant + Solid Cache)`,
  but the job gained `+ Redis` in its name, so every release dispatch failed at
  release-context with nothing published. The prefix now matches, and a spec checks every
  required contract job against the names in `ci.yml` so a rename cannot drift again.
- **Release candidate jobs find the downloaded artifact.** `actions/download-artifact` with
  `artifact-ids` extracts into `dist/<artifact-name>/`, so the digest check and the install
  in `dist/` failed with a missing file on every dispatch since the switch to artifact ids.
  Both downloads now set `merge-multiple: true`; the workflow spec requires it.
- **Release candidate tests accept a prerelease version.** The clean-install smoke specs
  pinned `2.0.0` as a literal in the dummy app's Gemfile, the loaded-version check, and a
  snapshot fixture, so the first prerelease failed them (Bundler never resolves a prerelease
  from an unpinned requirement). They now use `Woods::VERSION`. The candidate host also
  installs `webrick` so `woods-mcp-http` finds a Rack handler on Rubies that no longer ship one.
- **Inspector contract specs track the pinned `@modelcontextprotocol/inspector` version instead
  of a literal.** Bumping the dev dependency to 2.6.0 fixed the SDK bug where Inspector sent a
  legacy `logging/setLevel` call after negotiating the modern 2026-07-28 protocol, so the two
  `pending` stdio/HTTP examples in `mcp_inspector_contract_spec.rb` asserted a stderr message
  that no longer occurs. Those examples now assert a clean modern handshake, and every version
  literal in that file reads from `package.json` instead. `sdk_dependency_spec.rb`'s deliberate
  version-and-integrity trip wire is bumped to match the new pin.
- Reflect model callbacks from Rails' per-event chains instead of nonexistent
  per-kind readers; include `before_commit` and keep `callback_count` equal to
  the emitted callback list. Preserve framework callbacks with stable Proc/lambda
  source-site labels and address-free default callback-object descriptions in
  metadata and chunks, including Rails 6's `raw_filter`, so separate-process
  extractions of unchanged models remain equivalent. Preserve custom object labels.

- Explain the Zeitwerk 2.6.9 naming requirement in identifier-collision errors
  and upgrade guidance before suggesting changes to valid namespace wrappers
  on older-loader or classic-mode hosts (B-149).

- Stabilize controller inline callback and condition labels across processes and
  checkout paths, including action chunks; retain `unless` conditions in the
  generated filter-chain header (B-167).

- Publish metadata-only changes in local embedding snapshots without re-embedding
  unchanged source; retain no-op dumps and source-hash checkpoints (B-119).

- Search Boolean metadata fields as `true`/`false` consistently in SQLite and
  InMemory, preserving numeric `1`/`0` and null semantics (B-199, #356).

- Keep the default SQLite metadata database inside the effective `WOODS_OUTPUT`
  directory for embedding tasks, isolating indexes while preserving explicit
  database overrides (B-156). Existing databases are not moved; run `woods:embed`
  for the selected index after upgrading.

- Treat non-object JSON snapshots and files removed or made unreadable during
  a read as absent across lookup, listing, diffs, and unit history (B-158).

- Count corrupt and unreadable SHA-named JSON snapshots toward retention and
  evict them before valid history, preserving the just-captured snapshot and
  unrelated files (B-163).

- Count the final retrieval context after formatting and type-rank metadata,
  keeping `tokens_used` and its trace consistent with the configured counter
  or estimate (B-197, #354).

- Order tied hybrid retrieval candidates deterministically before graph seed
  selection, truncation and reciprocal-rank fusion across supported Ruby versions
  (B-192).

- Bound OpenAI embedding requests to 36 valid inputs, preserving chunk order and
  rejecting partial or dimension-inconsistent batches (B-157). Chunk-heavy runs
  use more HTTP requests to stay within the API's input and total-token limits.

- Match embedded NUL literally in SQLite metadata searches, including substrings after NUL; preserve ASCII case folding and literal wildcard characters (B-198, #355).

- Prevent single-component cache keys from colliding with multi-component or
  empty keys by uniformly length-prefixing components (B-155). Custom callers
  using persistent single-component keys should clear that cache domain on upgrade.

- Make middleware argument metadata, generated source and hashes stable across Rails processes by describing runtime identities structurally while preserving literal and nested configuration (#362).

- Omit per-unit git enrichment for shallow checkouts or unverifiable repository
  depth, with one warning and full-history recovery guidance, instead of
  reporting truncated commit counts as complete churn data (B-189).

- Validate direct/legacy Console scope arrays with the active SQL dialect and
  MySQL session quote modes, refusing subqueries hidden by mismatched quote
  stripping while retaining the supported tools' narrower scope grammar (B-154).

- Read and clear legacy Redis session indexes before any new record without
  `WRONGTYPE`; atomic SET/ZSET access tolerates concurrent index migration
  and keeps reader-only upgrades compatible with older SET writers (B-162).

- Allow full extraction when ActionMailer is absent and skip non-app mailers
  instead of publishing empty units at fabricated paths; share that ownership
  gate with incremental class discovery (B-153).

- Repair corrupt pipeline cooldown state on an explicit all-reset, including
  `pipeline_repair` in custom operator-configured servers; ordinary reads still
  deny operations and scoped resets preserve corrupt state (B-159).

- Normalize incremental change paths before deduplication and dispatch, including
  trailing root slashes, repeated separators and dot segments (B-148).

- Load lazy Rails routes before caching navigation helpers, preserving view-to-controller dependencies during fresh-process incremental extraction (#360).

- Reflect model methods after schema loading so full and incremental runs agree
  on Rails-generated constructors while preserving application overrides (B-202, #363).

- Parse job `perform_params` and shared `initialize_params` from Ruby parameter
  syntax, avoiding phantom names from keyword/default expressions while preserving
  the existing metadata fields and named rest/block arguments (B-151).

- Resolve ERB-backed Solid Queue recurring schedules using Rails configuration
  loading, including relative requires, conditional entries, aliases and custom
  environment sections (B-203, #364).

- Preserve navigation edges for real named routes such as `file_path`,
  `image_url`, `download_path`, and `root_path`; unresolved asset/filesystem
  helper names still produce no edge (B-152).

- Resolve and track app-owned nested model mixins through runtime source locations, refreshing includer source and callbacks on incremental edits (B-150, #361).

- Explain the full-extraction recovery for runtime job removals and bundle
  upgrades; missing gem-path warnings now include the bundle-update remedy
  without changing incremental discovery rules (B-165, B-166).

- Preserve all reverse dependencies on symbolic external targets such as `http_api` after incremental graph reloads and re-registration (B-193, #305).

- Preserve changes to nested `extracted_at` metadata when deciding whether to
  rewrite a unit; only Woods' top-level extraction stamp is ignored (B-147).
- Read per-unit git enrichment in one streamed HEAD history walk instead of
  repeated 500-path batches (B-195, #305). Merge commits compare with their first
  parent while all HEAD ancestry is visited; counts can change from legacy
  pathspec simplification. Optional enrichment now requires Git 2.31 or newer;
  incomplete/failed history is omitted with a warning. Run full extraction
  after upgrading to refresh retained metadata. Host speedup remains unmeasured.

- Apply the same app-owned path exclusions to full and incremental git enrichment;
  external, vendored, and node_modules units no longer gain empty git metadata (B-194).

- Prune default excluded package directories before recursively discovering
  `package.yml`, avoiding scans of indexes and snapshots under `tmp/` (B-196, #305).

- Preserve namespaced and CamelCase graph-retrieval subjects, keep snake_case
  lookup working, and exclude tracing instructions from fallback metadata searches (B-190).

- Order equal PageRank scores by identifier before assigning retrieval importance
  percentiles, making their ranking weights deterministic across Ruby versions
  and graph insertion orders (B-191).

- Reduce payload-seed metadata lookups by classifying each entry once. Preserve
  per-file hardlink/copy fallback, atomic publication and generation retention
  while reducing full and incremental seed overhead (#305).

- Keep runtime trace evidence for same-name instance and singleton methods separate, including inherited singleton owners and caller kinds. Legacy untyped events enrich instance methods only; re-record old singleton traces.

- Ruby trace enrichment now records the nearest observed calling Ruby method
  instead of the callee receiver. Recording keeps separate fiber stacks, handles
  recursive and unwound calls, and leaves outside-recording callers unknown
  without binding or backtrace inspection (#309).

- Scope per-file git metadata to HEAD history instead of every ref, excluding
  unmerged branches and tool checkpoints from churn and authorship (#319). Run
  a full `woods:extract` after upgrading to refresh previously published metadata.

- Full extraction no longer creates empty type directories at the index root
  before publishing its generation payload. Existing root directories and legacy
  flat-index files are preserved (#320).

- Watch startup reconciles environment-boot-covered restart inputs with one full
  extraction instead of repeatedly exiting 75. Live changes and changes during
  environment initialization still require restart; failed reconciliation and
  deleted restart inputs survive retries and supervisor restarts. Built-in
  watchers establish detection before startup extraction begins (#318).

- Add `console_mcp_http_enabled` (default `true`) so stdio-only Console setups
  can explicitly disable HTTP and its boot-time token warnings. Production
  still refuses to boot without a token when HTTP Console is enabled (#304).

- Solid Cache conditional writes on MySQL no longer claim ownership of a
  pre-existing row when the adapter reports matched rows as affected rows.
  Validate ownership using the per-attempt serialized payload, with live MySQL
  contention/recovery coverage and documented crash/eviction limits (#228).
- Keep Notion model/column/migration data and Unblocked full/partial documents tied to their exact extracted type. Refuse incomplete export reads before mutation, and preserve remote documents when same-name, same-file types cannot be represented safely by Unblocked's existing URI scheme.
Preserve the selected extraction type when framework search and recent changes read colliding identifiers. Session controller lookup and root outgoing-edge selection now retain the controller type. Public untyped lookup, downstream references and the bare-name multi-step context pool retain their existing contracts.
Obsidian export preserves same-name units of different types, their separate outgoing links, and original public identifiers. Collision-bearing vaults publish a version-2 typed manifest; ordinary version-1 manifests and note paths remain unchanged. Ambiguous bare targets are omitted with a diagnostic, and incomplete typed reads cannot trigger stale-note deletion.
- Reject ambiguous cross-type dependencies in session context with an actionable `ambiguous_identity` MCP error instead of silently selecting a source or reusing another type's context key. Leave unresolved controllers in the timeline without a misleading source reference. Pin candidate discovery and all assembly reads to one generation; retain typed controller roots, metadata-only timelines, and successful response shapes. Refs #213; this does not migrate global identifiers.
- Refresh Console credential indexes from a fresh encrypted-file and key snapshot, retain the last valid index when refresh fails, and update all live embedded servers without retaining abandoned servers. Each response scan uses one complete credential index.
Keep credential scanner refresh snapshots limited to live weakly referenced
scanners on older Ruby versions, avoiding unsafe receiver access after garbage
collection while preserving updates to every live Console server.
- Refuse incomplete native embedding input before changing stores or checkpoints, retaining legacy flat-index support while rejecting malformed JSON. A source-empty unit now retires superseded vectors and checkpoints its no-content state without calling the embedding provider (#442, #444).
- Terminate the evaluation command's owned process group on timeout, including ordinary descendants whose parent has already exited.
- Let only the hook that removes a recorded dead-owner marker replace its mkdir lock, so concurrent recovery does not leave all edits queued behind an abandoned empty directory.
- Refuse Obsidian exports that would overwrite unmanaged notes, indexes, settings, or sidecars. Preflight all destinations, record generated asset digests separately from the public manifest, and suppress sweeps on conflicts or write failures. Legacy assets are adopted only when byte-identical; changed legacy sidecars require inspection and backup or a fresh export directory.
- Coordinate `Woods.extract!` and `Woods.extract_changed!` with task/watch writers and raise on lock timeout or failed generation publication, so background jobs can retry unsuccessful extraction.
- Accept Rails 6.0 positional middleware options on Ruby 3 while preserving explicit keyword precedence, required bearer tokens, and unknown-option refusal. Add an installed-gem CI contract for all advertised direct runtime dependency floors, with a constrained Rails 6.0.0 fixture and recorded transitive resolution.
- Honor configured context-token defaults in Builder-created semantic/lexical retrieval, caches, and MCP while preserving explicit budgets and the legacy custom-collaborator fallback. Deprecate the inert similarity_threshold option with a warning instead of changing ranking behavior (#446).
- Preserve the dispatched controller's runtime class name in session traces, with a Rails-inflector fallback, so acronym namespaces retain source context in `session_trace`.
- Preserve each logical directory alias in polling and startup catch-up so an earlier irrelevant alias cannot hide an extraction input such as `app/models`. Detect cycles per traversal branch while retaining ignored-subtree pruning.
Accept ASCII case variants of the HTTP `Bearer` authentication scheme for Index and Console MCP. Token bytes, constant-time comparison, and existing delimiter rules remain unchanged. (#497)
- Console SQL validation now distinguishes keyword grammar from identically named functions before applying the read-only function allowlist. SQLite application-defined keyword functions are rejected before execution; ordinary window, predicate, and numeric pagination syntax remains supported.
- Report malformed generation marker shapes during embedded Index MCP startup as an actionable `ArgumentError` with the selected directory and published-layout guidance, matching executable preflight behavior. Preserve legacy flat and payload indexes and leave later generation-refresh error handling unchanged.
- Make file-backed session clearing idempotent for Unicode and punctuated IDs, and discard expired history before appending or merging legacy and encoded files. This prevents expired events from becoming visible again through record, read, or listing; live history, disabled TTL, and retention limits retain their existing behavior.
Dependency and dependent responses now disclose that published relationships are not exhaustive source-reference coverage, including compact and empty answers. Human witness labels say “witness types unambiguous” while preserving the JSON `typed_path_complete` contract. Successful traversal responses add `total_is_exact`; budget-limited text reports a root-inclusive lower bound and its cutoff reason, independently of pagination. (#470, #471)
GraphQL parent metadata and summary chunks now read the selected declaration's superclass, rather than borrowing a nested or sibling class's parent. Compact qualified declarations preserve their explicit parent; implicit, dynamic, or unavailable parents remain unknown. Identifiers and dependency classification are unchanged.
- Preserve the published generation when incremental extraction or named refresh encounters handled source errors. Failed consumers no longer replace last-good units with empty or partial output; watch retains the complete batch for retry.
- Make missing-index startup headlines describe an unresolved published index instead of implying that atomic indexes require a root `manifest.json`; retain the examined path, layout explanation and existing-index-first remedy (#482).
- Make `woods-mcp-start` resolve generation payload symlinks before checking their manifest, matching the library's index-root containment check. Preflight rejects escaping links and avoids manifest probes through broken links; contained links and symlinked index roots remain supported. The library already rejected escaping payloads before serving the index.
- Clarify lexical retrieval responses with actual included-source and considered-candidate counts alongside the shortlist limit. Charge count text to the existing estimated context budget across full, compact, outline and scoped results, distinguishing no matches from matching candidates whose sources do not fit without changing ranking or MCP response structure.
Stabilize mailer output across Rails processes by sorting action-name inventories consistently and labeling direct Proc defaults and callback filters by source location and callable kind. Preserve callback order, duplicate registrations and ordinary default value types without executing callables. Run a full extraction after upgrading to refresh retained mailer records; affected source hashes may change once. (#484)
- Stabilize mailer object callback labels across boots by reusing the model extractor's guarded default-representation formatter. Preserve custom labels, literal hexadecimal text, callback order, duplicates and conditions; do not execute callbacks or change non-Proc defaults. Run a full extraction after upgrading to refresh retained mailer metadata; stored index schemas are unchanged.
- Accept `WOODS_OUTPUT` after the explicit path and `WOODS_DIR` in Index MCP startup, while preserving the launcher's no-path error. Missing-index diagnostics now name the examined directory, describe atomic and legacy layouts, and suggest pointing at an existing index before re-extracting.
- Recommend explicit embedding-free lexical mode in no-provider startup and retrieval messages, including the required MCP environment change and restart; semantic defaults and typed errors are unchanged.
- Reconcile Rake tasks across all contributing files on incremental changes and deletions, retaining surviving definitions and removing obsolete source from shared tasks.
Scope PORO and lib `parent_class` metadata and source annotations to the selected declaration. Nested or sibling error classes no longer supply an unrelated superclass; implicit parents remain nil and explicit constant-path parents retain their names (#474).
- Reject pgvector HNSW `vector` widths above 2,000 before database writes, and reject invalid migration dimensions before creating files. Correct the 3,072-dimensional generator example and document explicit provider output sizing; no vector truncation or implicit conversion is performed (#524).
- Describe prepared prereleases without claiming RubyGems publication from VERSION alone, and retain the published 1.6.2 maintenance changelog so generated stable-version guidance stays accurate.
- Preserve actual GraphQL and gem-source types in `Woods::PublishedIndex` typed lookup and enumeration while retaining the `graphql` and `rails_source` family aliases (#518).
- Enforce `graph_analysis`'s advertised default of 20 rows per section and retain total/offset context on last and empty pages in every renderer. Correct the structure glossary: graph nodes include isolated units, and retriever entry counts depend on mode and store coverage (#519).
- Coordinate agent configuration apply and recovery on shared managed targets across application roots, preventing concurrent user-scoped installations from overwriting each other. Keep application-specific receipts, refuse stale plans, and report/protect every coordination path in previews (#520).
- Apply JSON temporal history limits after matching the requested unit, preserving access to retained records across gaps and deletions with SQLite parity (#521).
- Reconcile reused in-memory vector and metadata stores during full embedding rebuilds, removing vanished units and publishing empty corpora without changing incremental purge guards. Failed embedding preserves the previous promoted dump and checkpoint (#522).
Validate persisted JSON snapshot shapes before reading history or capturing the next snapshot. Unusable nested unit records and summary fields now warn and skip the entire snapshot, preserving valid legacy records, corrupt-file retention, and caller SHA validation (#492).
- Use the same JSON snapshot validity checks for reads and retention: reject filename/content SHA mismatches before selecting a capture baseline, and prune corrupt files before valid legacy snapshots with missing or null timestamps. Timestamp-less snapshots remain eligible for ordinary oldest-first retention.
Expose the paginated dependencies/dependents payload in `structuredContent.data` with every renderer, including packaged stdio and HTTP defaults, while preserving rendered text and existing tool arguments (#481).
- Stabilize direct Proc/lambda model validation option values in extracted and published metadata using callable kind and source-location labels, without executing them. Preserve validation order, duplicates, conditions and non-Proc values; nested containers are not recursively normalized. Run a full extraction to refresh retained validation metadata; index schemas are unchanged.
- Reconcile registered initializers deleted during watch downtime with a full extraction after a fresh environment boot, preserving whole-application runtime facts.
- Keep the stable extraction guard and output directory after `woods:clean`, so a concurrent writer can finish acquiring its lock safely.
Keep Console MCP application stdout redirected to stderr throughout stdio operation, with a dedicated pipe for protocol responses and notifications. Rails SQL/application loggers and runtime writes to standard output no longer corrupt JSON-RPC after boot. Preserve SDK framing, negotiation, errors, EOF and interrupt handling; use the rake launcher to capture Rails environment boot output too. (#536)
- Warn when Git cannot execute during extraction in an expected repository. Extraction remains usable without per-file history; intentional source archives and build-provenance fallback remain supported.
Guard generated Puma startup using plugin files in the active Woods gem, including Git/path bundles. Branches with an older Woods gem that lacks the plugin can boot Puma without a watcher. Explicit watcher installation updates now refresh an existing owned directive in place, preserving surrounding text, newline style, and removal ownership; repeating setup leaves it unchanged. Existing generated Puma setups should preview and apply `bin/rails generate woods:watch --operation update --mode puma` with a supporting bundle. (#542)
- Distinguish semantic retrieval corpus counts from structural index readiness. Known-empty in-memory stores now produce actionable embedding or explicit lexical-mode guidance; status reports local vector and metadata record counts by type without treating unavailable counts as zero. Preserve useful metadata-only retrieval and report counts from the currently served stores.
- Watcher startup generator refusals now exit nonzero, so unsupported Puma versions and installation conflicts cannot appear successful to automation. The existing diagnostics and file-preservation behavior remain intact (#544).
- Preserve application Bundler path, external configuration, group selection, and
  application environment during managed watcher installation preflight. Reset
  inherited activation state without making a working container bundle appear
  missing; retain selected lockfiles and frozen-resolution requests (#540).
- Correct linked-worktree Git mount guidance and the runtime repair warning to
  select the worktree-specific HEAD within the complete shared Git layout.
  Regressions cover exact branch/SHA, feature-only history and incremental paths
  after relocation. Document the need for full extraction when current Git
  metadata is required after a commit that does not trigger the source watcher.

### Testing

- The verifying-double sweep: 102 string-named `instance_double`s — which verify nothing
  when the constant isn't loaded — now either reference the real constant (26) or are
  honest plain doubles (76) (#219). `PhlexExtractor` went from 3 examples/~38% line
  coverage to 39 examples/99% (#219). Every spec directory now passes standalone; nine
  spec files only passed in the company of the full suite because earlier files loaded
  their constants first (B-109). Two order-dependent flakes fixed: `wait_for_threads`
  now fails loudly on a hung thread, and `tasks_spec` no longer leaks a mutated global
  configuration (#215, #216).
- **CI** (#220): workflows run on pushes to `main` as well as PRs (a bad merge previously
  went green by absence of a run); the unit axis adds Ruby 3.4 and the booted matrix adds
  Rails 8.1 rows; a new `live-backends` lane runs storage-adapter contract specs against
  real PostgreSQL+pgvector and Qdrant service containers plus an offline embed→retrieve
  round trip — every other storage spec drives doubles, which is how #181 shipped. The
  lane found B-108 on its first run.

- **The live-Redis session-tracer contract spec now runs in CI (M6).** The
  `spec/session_tracer/redis_store_live_spec.rb` suite from the P4 eviction
  rework was gated on `WOODS_RUN_LIVE_BACKENDS=1` but appeared in no CI
  job's rspec run, so its six examples (including the two-client Lua
  migration race) never executed anywhere. The `live-backends` job now
  lists it; that job already provides the ephemeral `redis` client install,
  the redis service, and `WOODS_REDIS_URL`.
- Raise the default-suite CI line-coverage floor from 85% to 90%, calibrated against current local and CI measurements. Branch coverage remains measured without a gate; per-file floors and combined opt-in coverage remain separate work.

### Security

- Preserve Console blocked-table boundaries for MySQL adjacent subtraction and
  whitespace/comment-separated qualified table names. Validate every SQL safety
  check with the active dialect and exercise PostgreSQL/MySQL Console requests in CI.
- Require MessagePack 1.8.2 or newer for the patched runtime buffer implementation.
- Require patched JSON 2.x (>=2.19.9, <3) so older supported Rails encoders
  retain their `quirks_mode` compatibility. Activate installed Index executables
  before optional libraries can select conflicting dependency versions.
- Update Inspector transitive dependencies `fast-uri` and `qs` to patched versions
  and audit the pinned Node dependency tree in CI.
- Redact protected Console fields before serialization, normalize the remaining values to their JSON-compatible representation, and redact and scan again before JSON or Markdown rendering. Symbol values and custom serializers cannot introduce unscanned credentials in the final response, and protected serializers remain uncalled. The direct credential scanner also scans Symbol values while preserving their type.
- Check resolved relations against the Console blocked-table policy before default model tools fetch records or counts, including association parent lookups; reuse the checked relation so dynamic default scopes are evaluated once.
- Refuse unsupported SQLite identifier and table-reference syntax before Console SQL execution, preserving blocked-table and function policies; ordinary bare and simple quoted identifiers remain supported.
- Preserve blocked-table visibility after subqueries and parenthesized JOIN predicates, including quoted aliases, across supported SQL dialects.

### Build

- Allow the exact 1.6.3 maintenance tag and branch from the released 1.6.2 base while keeping publication disabled until a separately reviewed candidate SHA is pinned. Preserve all CI, immutable-artifact, package-test and protected-environment release gates.

## [1.6.3] - 2026-09-22

### Build

- Add the explicit, no-publish preparation cycle for the 1.6.3 security maintenance release; keep version writes task-owned and publication dependent on a reviewed trusted-main SHA pin.

### Security

- Apply blocked-table policy to resolved model relations and SQLite table syntax before reads, retain table boundaries across comments, and reject quoted spellings of existing denied SQL functions.
- Scan the serialized Console response after protected-field redaction so Symbol values and custom JSON output cannot bypass credential scanning.

## [1.6.2] - 2026-09-18

### Fixed

- Refresh encrypted Rails credentials from disk when rebuilding the Console credential index, update every live scanner, and preserve the last valid index if refresh fails. Each response uses one consistent index snapshot.
Keep credential scanner refresh snapshots limited to live weakly referenced
scanners on older Ruby versions, avoiding unsafe receiver access after garbage
collection while preserving updates to every live Console server.
Keep JSON on `>= 2.19.9, < 3` so supported Rails encoders can serialize metadata after a fresh bundle resolution; JSON 3 removes their `quirks_mode` option. Bound MessagePack below 2 and Railties below 9, retaining their existing minimum versions and the strict package-build gate.
- Preserve version-aware missing-tool guidance with MCP 0.23 by installing its dispatch override before the SDK captures request handlers.

### Build

- Add a no-publish, one-off 1.6.2 maintenance preparation flow and installed-package CI. Disable the legacy automatic publisher; publication requires the trusted main maintenance profile and its reviewed candidate SHA.

### Security

- Require MCP 0.23.0 or newer within the 0.x line for upstream transport security fixes; run `bundle update woods mcp` when upgrading. Ruby 3.0 remains supported. The newer SDK removes the old json-schema/addressable dependency chain. Existing Index and Console HTTP origin settings now reach the SDK Host/Origin guards; cross-origin browser access requires the actual configured port.

## [1.6.1] - 2026-07-22

### Fixed

- **Incremental extraction crash on multi-unit files.** `woods:incremental` raised
  `NoMethodError: undefined method 'identifier' for an instance of Array` when re-extracting a
  unit whose extractor returns several units from one file (a `.rake` file defining multiple
  tasks; i18n, migration, and lib files are shaped the same way). `Extractor#re_extract_unit`
  now normalizes the extractor result to an array and registers and writes each unit, matching
  how full extraction already handles per-type results. Full extraction was unaffected.

## [1.6.0] - 2026-07-16

### Added

- **MCP update awareness.** A new `Woods::UpdateCheck` module performs a best-effort,
  24h-cached RubyGems lookup for a newer `woods` release (disable with
  `WOODS_NO_UPDATE_CHECK=1`). The Index Server's `woods_status` tool now reports
  `server.update` (`current_version` / `latest_version` / `update_available`), and a call to a
  tool the installed gem doesn't define now returns version-aware guidance ("not available in
  the installed Woods vX — run `bundle update woods`") instead of a bare "Tool not found". This
  keeps agents that follow a newer guide skill from silently failing against an older gem.
- **Claude Code plugin.** The three user-facing guide skills (`woods-setup`,
  `woods-mcp-config`, `woods-diagnose`) are now packaged as the `woods-plugin`, distributed
  from the [`lost-in-the/plugins`](https://github.com/lost-in-the/plugins) marketplace suite
  via a `git-subdir` source (installs fetch only the `plugin/` subtree, not the whole gem).
  Install with `/plugin marketplace add lost-in-the/plugins` then
  `/plugin install woods-plugin@lost-in-the-plugins`. Each skill gained a **Version Preflight**
  step so agents operate only against the installed Woods version (≥ 1.5.0) instead of
  suggesting tools or tasks an older gem lacks.

### Changed

- The user-facing guide skills moved from `docs/skills/` to `plugin/skills/` to form a valid
  Claude Code plugin root (`plugin/.claude-plugin/plugin.json`). In-repo dev-workflow skills
  under `.claude/skills/` are unaffected and remain undistributed.

### Security

- **Console `sample`/`recent` tools now validate `columns` against the model's
  real columns.** They passed the raw array to ActiveRecord's `.select`, which
  treats string args as SQL fragments — a crafted column could smuggle a
  subquery into the SELECT list, bypassing TableGate and column redaction
  (`pluck` already validated; `sample`/`recent` didn't).
- **`trace_flow` sanitizes the entry point before building the flow file path.**
  Only `::`→`__` was applied, so `/` and `..` in a client-supplied entry point
  could traverse outside the `flows/` directory (a file-read oracle over the
  HTTP transport). Both path segments now go through the `FilenameUtils`
  allow-list.
- **TableGate's SQL table detector no longer misses tables on PostgreSQL.** It
  hardcoded MySQL literal-stripping, so on PostgreSQL (`standard_conforming_strings`)
  the MySQL `\'` rule could over-strip and swallow a real `FROM <blocked>`
  clause. It now strips under both dialects and unions the identifiers.
- **TableGate no longer misses a table hidden behind a comment marker inside a
  string literal.** `SqlNoiseStripper` stripped comments *before* literals, so
  `SELECT '-- ' FROM blocked` had its real `FROM blocked` swallowed as a line
  comment and slipped past the gate. Comment- and literal-stripping now run in a
  single combined left-to-right pass (`SqlNoiseStripper.strip_noise`) — a
  comment marker inside a literal, and a quote inside a comment, are each
  protected by whichever opens first. `SqlValidator` and the scope-template
  guard route through the same pass.
- **`EvalGuard` rejects `%x` shell literals with any delimiter — including
  whitespace.** The delimiter check excluded `\s`, but a newline is a valid `%x`
  delimiter (`%x\ncmd\n` compiles and executes), so it slipped through to
  `instance_eval`. The check now matches any non-word delimiter (`[^\w]`).
- **`PipelineLock` no longer allows two processes to hold the lock.** Both the
  stale-lock takeover and the release path had TOCTOU windows: a process that
  passed the staleness check could rename away — or a plain read-then-unlink
  release could delete — a competitor's *fresh* lock, so both would "hold" it.
  Takeover now re-verifies the retired file is still stale (restoring it and
  backing off if a competitor already took over), and release renames the file
  aside and re-checks its ownership token before deleting.

### Fixed

- **Incremental extraction no longer corrupts the index.** `rake woods:incremental`
  overwrote `manifest.json` with zero counts, captured an empty temporal snapshot
  (making the diff report every unit as deleted), wrote absolute file paths into
  the index, and re-indexed affected units with a null `estimated_tokens`.
- **Retrieval ranking signals work on real backends again.** Recency, importance,
  type-match, and diversity read metadata with symbol keys, but every store
  returns string keys — so all four scored every unit at their neutral fallback
  in production. The ranker now reads both key forms.
- **The embedding cache is now scoped to the provider model.** The cache key was
  `SHA256(text)` with no model, so a persistent shared backend served the
  previous model's vector after a model switch. `model_name` is now part of the
  key — a plain attribute rather than `dimensions`, whose Ollama implementation
  is a live `embed('test')` probe (keying on it made every cache lookup, hits
  included, depend on the provider being reachable, and defeated the cache while
  the backend was down).
- **`callback_count` reports real counts.** It called the nonexistent
  `CallbackChain#size`, which raised and left the count silently at 0 for every
  model; switched to `#count`.
- **`ResolvedConfig` is now deeply immutable.** Nested strings in
  `embedding_provider`/`stores` stayed mutable, so the frozen snapshot could be
  corrupted in place.
- **Model dependency edges are correct for nested and re-registered units.** The
  `ModelNameCache` alternation matched a prefixed parent (`Library::Book` for
  `Library::Book::Chapter`); `DependencyGraph#register` left stale reverse edges
  on re-registration, inflating incremental blast radius.
- **Precomputed request flows are no longer empty/stale.** `FlowPrecomputer` ran
  before unit JSON was written to disk; it now runs after `write_results`.
- **`trace_flow` resolves precomputed flows again.** The reader allow-listed the
  entry point but the writer left the action name raw, so a flow for an action
  outside `[A-Za-z0-9_-]` was written under one filename and looked up under
  another (silently falling back to live assembly). Both sides now derive the
  filename from the shared `FilenameUtils.flow_filename`.
- **Flow annotation no longer resurrects deleted units.** On a full extraction
  with `precompute_flows`, refreshing a type's `_index.json` rebuilt it from a
  disk glob of the never-wiped output dir, re-adding unit files for classes
  deleted from the app since the last run. The index is now rebuilt from the
  in-memory `@results` (the incremental path, which only holds changed units,
  still rebuilds from disk).
- **`FlowAssembler` no longer reports DAG diamonds as cycles**, and
  `IndexArtifact#promote` no longer accepts sibling directories that merely
  share a name prefix with `dumps/`.
- **`implicit_belongs_to` metadata is accurate.** It was flagged on every
  ActiveRecord presence validator; it now keys on `belongs_to` reflections.
- **Dependency scanning ignores commented references consistently** across all
  three passes (a commented `Library::Book` still produced a ghost edge), while
  keeping references that follow a `#` *inside a string literal* (`link_to "Tag
  #ruby", Article.recent`). Comment-stripping is string-literal-aware — a plain
  `#…` regex ate the rest of such lines and dropped the real edge.
- **`pipeline_extract(incremental: true)` requires `changed_files`** instead of
  silently re-extracting nothing while reporting success.
- **`pipeline_diagnose` classifies by the supplied error class** (it built a bare
  `StandardError`, so every `Timeout`/`Net::`/`Errno` error came back
  `:unknown`).
- **`notion_sync` honors the `NOTION_API_TOKEN` env var**, matching the gate that
  registers the tool (ENV-only hosts previously saw the tool but every call
  failed). A *blank* env var (docker-compose `${NOTION_API_TOKEN}` interpolation
  of an unset host variable) is now treated as absent rather than masking a
  configured token or passing through as a blank bearer. All four resolution
  sites (exporter, `notion_wired?` gate, tool handler, rake task) share
  `Woods.resolve_notion_token`.
- **Embedded documents include the `dependencies:` line again** — the indexer
  leaves dependency hashes string-keyed and the text preparer only read symbol
  keys.
- The MCP CLI integration spec no longer fails under a POSIX/C locale (UTF-8
  subprocess output is normalized before regex matching).
- **`CircuitBreaker` admits only a single probe in `half_open`.** It let every
  concurrent call through while half-open (a thundering herd against a
  recovering service), and a slow probe's success could wipe failures recorded
  by an overlapping probe. Concurrent probes are now rejected with
  `CircuitOpenError`, and an optional `success_threshold` requires N consecutive
  successful probes to close (default 1). Recovery accounting is also keyed to
  the per-call probe flag, not the shared state: a stale call admitted while the
  circuit was *closed* that completes after the transition to `half_open` no
  longer counts as the probe (it could otherwise close the circuit — or clear a
  concurrent probe's slot — while the service was still down).
- **`Retry-After` honors the HTTP-date form.** The Notion and Unblocked clients
  parsed the header with `.to_f`, turning an HTTP-date into `0.0` and retrying
  immediately against a throttling server. A shared `Woods::RetryAfter` helper
  now handles both the delta-seconds and HTTP-date forms.
- **The MCP pipeline lock is no longer racy under the HTTP transport.** The
  `@pipeline_mutex ||= Mutex.new` lazy init let two concurrent handlers create
  separate mutexes and run two pipelines of the same kind; the mutex is now
  eagerly initialized.

### Changed

- Directory globbing and dependency deduplication across the extractor fleet are
  centralized in `SharedUtilityMethods#find_files_in_directories` and
  `SharedDependencyScanner#consolidate_dependencies` (behavior-preserving).

### Documentation

- Added an in-container Index Server section to `DOCKER_SETUP.md` (#139),
  corrected stale tool counts, corrected backend config examples that referenced
  nonexistent adapters (#83), and listed the previously-undocumented rake tasks.

## [1.5.0] - 2026-06-23

### Added

- **Rails 6.0 support: the `railties` floor is lowered from `>= 6.1` to `>= 6.0`**
  (#135). Woods runs cleanly on the Rails 6.0 series — extraction and index-MCP
  serving need no 6.1-only API. The only 6.1-introduced calls touched
  (`connection_db_config`, `has_many_inversing`) are `respond_to?`-guarded and
  degrade on 6.0; a regression spec locks that in.
- **CI now runs a Rails version matrix plus a booted-app extraction test** (#136).
  `Appraisals` + `gemfiles/rails_*.gemfile` exercise Rails 6.0, 6.1, 7.0, 7.1,
  7.2, and 8.0; the matrix excludes invalid Ruby×Rails pairs (e.g. Rails 6.0 only
  on Ruby 3.0) and adds a **Ruby 4.0** lane. A new booted-app test
  (`spec/integration/booted_extraction_spec.rb`, against the minimal `spec/dummy`
  app) boots Rails in-process and runs a real end-to-end extraction, asserting a
  non-zero unit count and the expected models/associations — gating the
  version-sensitive introspection path the unit suite (which stubs Rails) can't.

### Changed

- **The Index Server now boots in pattern-only mode by default when no embedding
  index is present** (#138). Since 1.3.0, `woods-mcp` raised `MissingArtifact` at
  boot unless `woods.json` existed or `WOODS_ALLOW_AUTODETECT=1` was set — which
  surprised the most common setup: `rake woods:extract` with no embedding
  provider, where pattern/regex/structural search works perfectly. The server now
  auto-detects by default: it serves all always-on tools (`lookup`, `search`,
  `dependencies`, `structure`, `graph_analysis`, `pagerank`, …) with no env var,
  and `codebase_retrieve` (semantic search) activates automatically once an
  embedding provider is configured. Set `WOODS_REQUIRE_INDEX=1` to restore
  fail-closed behavior (raise `MissingArtifact` when `woods.json` is absent).
  `WOODS_ALLOW_AUTODETECT` is retained as a no-op for backward compatibility.

### Fixed

- **`manifest.json` no longer reports a stale `git_branch`/`git_sha` in a git
  worktree** (#137). In a linked worktree, `.git` is a file pointing at the real
  git directory (often an absolute host path). When that directory couldn't be
  resolved — e.g. inside a container where the host path isn't mounted — git
  enrichment failed silently and the branch/SHA fell back to a baked
  `GIT_BRANCH`/`GIT_SHA` build arg, reporting an unrelated branch. A new
  `Woods::GitProvenance` resolves provenance with worktree-aware plumbing
  (`git -C <root> rev-parse`), and emits `"unknown"` when a `.git` is present but
  the ref can't be resolved (the worktree case) rather than a misleading value.
  The `GIT_BRANCH`/`GIT_SHA` env vars are honored only when there is **no** `.git`
  at the root at all (a non-repo checkout — e.g. a Docker `COPY` that excludes
  `.git` — with build args supplying the SHA) or git is unavailable. Temporal
  snapshots skip an `"unknown"` SHA so it can't key or collide a snapshot.

## [1.4.1] - 2026-06-10

### Fixed

- **Unblocked sync: multiple units sharing one file no longer collide on a single
  URI** (#130). A document's URI derives from `file_path`, so a file defining
  several extracted units (nested/namespaced classes, STI subclasses, multiple
  classes in one `.rb`) mapped every unit to the same URI — the remote document
  was overwritten per unit (only the last survived) and, under the content-hash
  manifest, those units re-pushed on every run. The exporter now detects files
  shared by more than one synced unit and disambiguates: the lexically-first
  identifier keeps the bare blob URL, siblings get a `?unit=<identifier>` suffix.
  Solo files (the overwhelming majority) are untouched. Sibling of the
  no-`file_path` guard shipped in 1.4.0.

## [1.4.0] - 2026-06-10

### Added — Incremental Unblocked sync (PR #128)

- **`woods:unblocked_sync` is now incremental.** A new `Woods::Unblocked::SyncManifest`
  (JSON at `<output_dir>/unblocked_sync_manifest.json`) records the content hash and
  remote document id of everything last pushed. Each run skips unchanged documents,
  pushes only new/changed ones, and deletes documents whose source unit disappeared.
  A missing manifest (first run / CI cache miss) degrades to a correct full re-push
  that rebuilds it; steady state on an unchanged codebase costs ~0 API calls (was
  ~800–1200 per run). Persist the manifest across CI runs via your provider's cache —
  see `docs/UNBLOCKED_INTEGRATION.md`.
- **Deletion safety.** Orphan purging is skipped when the daily API budget exhausts
  mid-run, and a mass-deletion guard refuses to delete more than 30% of a ≥10-entry
  manifest in one run (`UNBLOCKED_FORCE_PURGE=1` overrides) — protection against
  syncing a partial index. `UNBLOCKED_FORCE_FULL_SYNC=1` re-pushes everything (use
  after a document-format change). Both flags parse `1`/`true`/`yes` (case-insensitive).
- **`Client#list_documents` / `#all_documents`** — paginated document listing with
  client-side collection filtering, used to reconcile remote document ids when the
  manifest is missing. Cursors are URL-encoded and a page without a cursor id stops
  pagination rather than looping against the rate budget.
- **`Woods::Unblocked::ApiError`** (subclass of `Woods::Error`) carries the required
  HTTP `status` of failed API calls; a 404 on delete is treated as already-gone.
  **`Woods::Unblocked::BudgetExhaustedError`** (also a `Woods::Error` subclass) is
  raised by the rate limiter, so budget detection no longer depends on message text.
- **CI-visible failures.** `woods:unblocked_sync` exits non-zero when the sync
  recorded errors (delete failures are now surfaced in the error list too). The one
  tolerated shape is budget exhaustion with partial progress — the expected
  cold-start outcome, which converges on the next run. Reconcile aborts loudly on
  auth failures (401/403) instead of burning the budget on doomed calls.
- **Deterministic document bodies.** `DocumentBuilder` sorts every rendered collection
  (associations, dependents, routes, enums, scopes, concerns, callbacks) so an
  unchanged unit always produces byte-identical output — the precondition for
  hash-based change detection.
- **`Client#create_collection` defaults `iconUrl`** to the repo-hosted Woods mark.
  The live API rejects collection creation without an `iconUrl` despite the API docs
  marking it optional (documented quirk).
- **Branding.** Tree Rings logo set under `assets/` (marks, wordmark lockups, PNG
  exports); README wordmark.

### Fixed

- `Client#list_collections` no longer raises `TypeError` on the live API's bare-array
  response.
- API error messages now surface RFC7807 `title`/`detail` fields (previously
  "Unknown error").
- `require 'woods/unblocked/client'` works standalone (previously needed `woods`
  loaded first).
- Units without a `file_path` are skipped instead of synced. Previously every
  such unit fell back to the bare repo URL as its document URI — and since URIs
  are the upsert key, they silently overwrote each other in the collection
  (and would have ping-ponged the new manifest hash every run).

### Build

- The suite now installs and runs on Ruby 4.0: the optional `tokenizers` gem (whose
  native extension cannot build against the Ruby 4.0 ABI) is gated behind
  `install_if (Ruby < 4.0)`, and `benchmark` (no longer a default gem in 4.0) is
  declared explicitly. Lockfile unchanged.

## [1.3.0] - 2026-05-13

### Upgrade Notes

Two behavior changes are worth pre-reading before you bump:

- **The MCP Index Server (`woods-mcp`, `woods-mcp-http`) no longer silently degrades to pattern-only search when it can't find a real index.** Hosts that ran 1.2.0 without writing `woods.json` got an empty-store retriever that quietly served degraded results. After this release, the bootstrapper raises `Woods::MCP::MissingArtifact` at boot unless one of these is true: (a) you've run `rake woods:embed` against this checkout (writes `woods.json` + dumps under `output_dir`), or (b) you explicitly opt into the legacy env-var auto-detect path with `WOODS_ALLOW_AUTODETECT=1`. The Shape-2 ("shared filesystem") preset documented under `docs/CONFIGURATION_REFERENCE.md#deployment-shapes` is the supported way to ship pre-built indices alongside a separate MCP process.
- **Console MCP is opt-in.** The Index Server is unaffected. Hosts that mounted `Woods::Console::RackMiddleware` in 1.2.0 already saw it short-circuit at the entry points (Console MCP was disabled in 1.2.0 after an audit). To re-enable it under the new five-layer defense stack, set `config.console_mcp_enabled = true` in your Woods initializer and review the threat-model walkthrough in `docs/CONSOLE_MCP_SETUP.md`. No host automatically re-enables Console MCP on upgrade.

The `mcp` runtime gem is now pinned to `>= 0.9.2` (was `~> 0.6`) — see the `### Security` block below.

### Added — `console_eval` opt-in (backlog B-053, issue #87)

- **Embedded `console_eval` is now opt-in and runs the full five-control contract.** Previously refused unconditionally at dispatch. Opting in requires `WOODS_CONSOLE_UNSAFE_EVAL=true` (or `config.console_unsafe_eval_enabled = true`) AND a `Woods::Console::Confirmation` collaborator AND a JSONL audit-log path. Any missing collaborator raises `Woods::ConfigurationError` at boot — fail-closed by design. The flag still refuses to boot in `Rails.env.production?`.
- **Execution path: EvalGuard → Confirmation → SafeContext → Timeout → AuditLogger.** `EmbeddedExecutor#handle_eval` invokes each control in order. `EvalGuard.check!` refuses credential/reflection/shell/network payloads before parsing completes. `Confirmation#request_confirmation` delegates to the host-provided callback. The code runs inside the `SafeContext` rolled-back transaction and is wrapped in `Timeout.timeout(1..30s)`. Every outcome (guard-refused, denied, ok, error) writes exactly one audit entry with `CredentialScanner`-redacted params.
- **New config attrs.** `Woods.configuration.console_unsafe_eval_confirmation` and `console_unsafe_eval_audit_log_path` — host-level defaults for the two required collaborators. Explicit kwargs on `Server.build_embedded` / `Woods::Console::RackMiddleware` take precedence.
- **Updated operator banner.** The stderr banner now reads "console_eval is LIVE on this process" (previously said "scaffolding is active. Execution is STILL NOT IMPLEMENTED") — it reflects that execution is wired.

### Added — Persistence & Bootstrap arc (PRs #73–#79)

- **Shape-2 (shared filesystem) support.** A new `:shared_filesystem` preset makes the "rake embed writes to `output_dir`, separate `woods-mcp` server reads from disk" shape a first-class deployment option. All stores in-memory at runtime; persistence is handled by the Snapshotter's atomic dumps. No `sqlite3` gem required — works on MySQL- and Postgres-only hosts. See `docs/CONFIGURATION_REFERENCE.md#deployment-shapes` and `docs/BACKEND_MATRIX.md#persistence-story`.
- **Typed MCP exception hierarchy.** `Woods::MCP::BootstrapError` with subclasses `MissingCredential`, `MissingArtifact`, `ConfigMismatch`, `DimensionMismatch`, `UnsupportedArtifact`. `Woods::MCP::ProviderUnreachable` lands as a sibling (recoverable, caught internally for degraded start). `Woods::Storage::InapplicableBackend` signals Snapshotter misuse on durable backends. Host apps rescuing `Woods::Error` continue to catch everything; `ConfigurationError` only catches declared-config-shape problems.
- **On-disk dump format.** `output_dir/dumps/<ISO8601>/` directories with atomic `latest` pointer flipped last. Vectors are packed float32 in a `WVF1` binary format (magic + schema_version + dimension + vector_count + gem_version + model_name header, followed by the float blob and a `vectors.idx` sidecar). Metadata is streaming MessagePack in a `WMD1` format. Both formats are schema-versioned and refuse newer-than-supported artifacts with `UnsupportedArtifact`.
- **`output_dir/woods.json` resolved config snapshot.** The embed run writes the resolved provider (class, model, host, dimension, gem_version) so the MCP server boots against the same config without re-reading env vars. `Woods::ResolvedConfig` validates schema_version on load and exposes `#matches?`, `#assert_compatible!` for drift detection.
- **`Woods::Storage::Snapshotter::Vector` / `::Metadata`.** Dump/load seams that the Indexer calls on embed completion and the Bootstrapper calls at MCP boot. `Snapshotter` is its own namespace so persistence stays off the `Storage::*::Interface` contracts — pgvector / Qdrant / SQLite adapters remain persistence-free.
- **`Woods::IndexArtifact`** — Whole Value wrapping `output_dir` path semantics: `config_path`, `dumps_root`, `latest_dump_path`, `fresh?`, `new_dump_dir`, `promote`, atomic `write_config`. Centralises previously-scattered path knowledge.
- **`Woods::MCP::ConfigResolver`** — extracted resolver that reads `woods.json` (if present), validates compatibility against the live host config, or raises `MissingArtifact` when no snapshot exists and `WOODS_ALLOW_AUTODETECT=1` isn't set. Returns `(config, source)` where source is `:snapshot`, `:host_config`, `:autodetect`, or `:none`.
- **`Woods::MCP::ProviderProbe.reachable!`** — pure predicate raising `ProviderUnreachable` on Ollama / OpenAI probe failure. Carries `url` and `reason` (e.g. `"connection_refused"`, `"timeout"`, `"unauthorized"`) for grep-friendly diagnosis.
- **`Woods::MCP::BootstrapState`** — thread-safe `:initializing → :hydrating → :hydrated | :degraded | :failed` state machine. Exposed by the `woods_status` MCP tool under a new `bootstrap:` block so operators can answer "why is semantic search disabled?" with one tool call.
- **`Configuration#dump_retention_count`** — number of `dumps/<ISO8601>/` directories to keep after a successful embed. Default 3. Older dumps are removed; the directory currently referenced by `latest` is always preserved.
- **`WOODS_ALLOW_AUTODETECT=1`** — opt-in env flag for the legacy env-var auto-detect path when `woods.json` is absent. Without the flag (and without a snapshot), the MCP server raises `MissingArtifact` at boot rather than silently degrading.
- **`exe/woods-mcp` / `exe/woods-mcp-http` top-level rescue.** Typed `BootstrapError` subclasses are caught and printed as `<ClassName>: <message>` to stderr before `exit 2`. Grep-friendly for ops dashboards.
- **`msgpack` added as a runtime gem dependency** (required for `WMD1` metadata serialization). Only loaded when the Snapshotter's metadata path is reached; pgvector / Qdrant users don't pay the load cost.
- **`bench/vector_query_and_serialization.rb`** — standalone Phase-0 benchmark harness measuring cosine kernel latency + allocation count and serialization round-trip for pack("e*") vs Marshal vs MessagePack vs JSON. Writes `tmp/bench_results/phase0.json`.
- **`spec/performance/vector_search_latency_spec.rb`** — opt-in (`:perf` tag) wall-clock regression guard for the kernel. Excluded from the default suite; runs via `rspec --tag perf` or `WOODS_RUN_PERF_SPECS=1`.
- **`docs/design/PERSISTENCE_AND_BOOTSTRAP.md`** — full design doc for the arc. Documents decision log (MessagePack rejected for vectors, `persistent?` on Interface rejected, fail-loud vs degraded-start split, streaming append deferred) and explicit out-of-scope items.

### Changed — Persistence & Bootstrap arc

- **`VectorStore::InMemory` flat-buffer backing.** `@ids` + `@vectors_flat` (single contiguous `Array<Float>`) + `@metadata` + `@id_to_index` + `@tombstones`, replacing the old hash-of-hashes. Strided cosine access; tombstone-based deletes preserve iteration stability across dumps. First-store sets dimension; subsequent stores assert compatibility.
- **Cosine kernel is now a while loop over Array indices** rather than `zip.sum`. Per-query allocations drop from ~9.8M to 2 on a 12k-vector corpus; wall-clock halves. Bit-equal correctness guarded against the reference `zip/sum` implementation (1e-12 tolerance).
- **`VectorStore::Interface` + `MetadataStore::Interface`** gain `#each_entry` and `#bulk_load`. The Snapshotter consumes these; durable backends (pgvector, Qdrant, SQLite) aren't required to implement them — they never see the Snapshotter path.
- **`Builder.build_retriever` accepts `vector_store:` / `metadata_store:` kwargs** so the Bootstrapper can inject hydrated stores. Default behaviour (no kwargs) is unchanged — fresh empties are constructed from config.
- **`Builder.build_metadata_store` / `build_graph_store` are now public** (already-public `build_vector_store` had been the odd one out). Tasks.build_embed_indexer now wires them through.
- **`Builder.build_embedding_provider` strips `SNAPSHOT_ONLY_KEYS` from `embedding_options`** before splatting into the provider constructor. `:dimension` lives in `embedding_options` for `ResolvedConfig`'s sake but isn't part of the Ollama/OpenAI API — without the filter, any config declaring a dimension raised `ArgumentError` at boot.
- **`Bootstrapper#build_retriever` no longer silently degrades.** Missing config + no `WOODS_ALLOW_AUTODETECT=1` now raises `MissingArtifact`. Unreachable provider starts the server in the `:degraded` state (retries on first query), visible in `woods_status`. Silent fallback to pattern-based search is gone — it was the core failure mode the arc set out to eliminate.
- **`MetadataStore::InMemory` stringifies symbol keys on store** so `Snapshotter::Metadata` round-trips (MessagePack doesn't preserve Ruby Symbol type on deserialization).
- **`Bootstrapper` hydrates `VectorStore::InMemory` metadata from the `MetadataStore` after load** — `vectors.bin` carries only the float blob to stay mmap-friendly; per-vector metadata lives in `metadata.msgpack`. The back-fill step keeps `VectorStore#search`'s filter predicates working after a dump/reload cycle.

### Fixed — Persistence & Bootstrap arc

- **`Tasks.build_embed_indexer` now wires `resolved_config`, `metadata_store`, `dump_retention_count`.** Without these, `Indexer#persist_snapshot` wrote `vectors.bin` + `latest` but never wrote `woods.json` — breaking the standalone `woods-mcp` boot path entirely. The spec suite missed this because Indexer specs used doubles for the Snapshotter.
- **`Bootstrapper` hydrates the retriever from Snapshotter dumps at boot** (PR #79). The previous stub returned a retriever with empty stores regardless of the dumps on disk — the entire Shape-2 payoff was unrealized until this fix landed.
- **`ConfigResolver.populate_from_stored` reads `OPENAI_API_KEY` from env** when the stored config says OpenAI. `woods.json` deliberately omits credentials; without this lookup, the MCP server crashed with a raw `ArgumentError: missing keyword: api_key` that the top-level `BootstrapError` rescue didn't catch. Now raises typed `MissingCredential` with an actionable message.
- **`Snapshotter::Vector` header parsing raises `UnsupportedArtifact` on truncated files** rather than the `NoMethodError: undefined method 'unpack' for nil` it produced on a 21-byte file that passed the old 20-byte guard. Minimum-length check raised to 28 bytes plus incremental checks before each unpack.
- **`ResolvedConfig.from_hash` schema-version check uses `<=` not `==`** to match the binary Snapshotters. A future `schema_version = 1` file loaded by a `SUPPORTED_SCHEMA_VERSION = 2` gem now loads cleanly. `schema_version = 0` is still rejected (positive-version guard).
- **`Bootstrapper.hydrated_vector_store` / `hydrated_metadata_store` propagate `ArgumentError`** from Snapshotter dump_dir validation instead of silently returning nil. Misconfigured `output_dir` is a config bug, not a transient I/O issue — operators need to see it.

### Fixed — Ollama embedding (PRs #68–#72)

- **Ollama embedding no longer fails with `400 "the input length exceeds the context length"`.** Two issues compounded into a single runtime failure when indexing real Rails codebases against Ollama: (a) the provider hard-coded `num_ctx = 8192` for every model, but Ollama's `/api/embed` enforces each model's *native* context length regardless of `options.num_ctx` ([ollama/ollama#14186](https://github.com/ollama/ollama/issues/14186)) — `nomic-embed-text`'s native ceiling is 2048, and any request larger than that was rejected outright; (b) the indexer's "does this unit need chunking?" check was based on a chars/token estimate that under-counts dense Ruby source (CamelCase constants, callback DSLs, symbol-heavy code), so chunks that looked safe by char count still exceeded the token budget.

### Added

- **Per-model context-length registry (`Woods::Embedding::Provider::Ollama::MODEL_CONTEXT_LENGTHS`).** `num_ctx` is now auto-selected from the configured model name: `nomic-embed-text` → 2048, `bge-m3` → 8192, `snowflake-arctic-embed2` → 8192, `mxbai-embed-large` → 512, `snowflake-arctic-embed` → 512, `all-minilm` → 256. Unknown models fall back to 2048 (Ollama's embedding default). Explicit `num_ctx:` overrides continue to win when set. `Provider::Ollama#max_input_tokens` reports the selected value so the chunker can size inputs correctly.
- **`Woods::Embedding::TokenCounter` — optional exact-token accounting via the `tokenizers` gem.** Loads the `bert-base-uncased` WordPiece tokenizer (the base every BERT-family embedding model uses) and re-verifies every chunk client-side. Catches the 10–20% gap between char-based estimates and Ollama's internal count on dense Ruby source. Falls back to a 1.5 chars/token ratio when the gem isn't installed, so Woods works unchanged without it — `gem 'tokenizers', '~> 0.5'` is recommended for any Ollama setup.
- **Token-aware `Indexer#needs_chunking?`.** When a `TokenCounter` is present, the indexer consults it before deciding to chunk — a char-count-safe but token-count-over-budget unit now gets split instead of sent to Ollama and rejected.
- **New `docs/EMBEDDING_MODELS.md`** — comparison of the five supported Ollama embedding models (context, dimensions, disk size), instructions for switching models (including the dimension-change re-index requirement), a walkthrough of the `num_ctx` regression and how Woods works around it, and the procedure for adding a new model to the context-length registry.

### Changed

- **Ollama embedding configuration — `base_url:` keyword corrected to `host:` in user docs.** `Woods::Embedding::Provider::Ollama#initialize` has always accepted `host:` (never `base_url:`), but several doc examples showed `base_url:` — following them would raise `ArgumentError` on boot. `CONFIGURATION_REFERENCE.md`, `TROUBLESHOOTING.md`, `FAQ.md`, `GETTING_STARTED.md`, and top-level `README.md` snippets are corrected. No code change — this is documentation catching up to long-standing code.
- **`BACKEND_MATRIX.md`** — Ollama section expanded to a full model table with native context, dimensions, and disk weights for each supported model; adds a "Self-hosted + large units" selection-guidance row pointing to `bge-m3`.

### Security

- **`mcp` gem bumped from `~> 0.6` to `>= 0.9.2, < 1.0` to close [CVE-2026-33946](https://github.com/anthropics/mcp/security/advisories) (HIGH).** The vulnerability is in the upstream `mcp` gem's STDIO transport, not in Woods' use of it, but every Woods install transitively depended on the affected versions. Hosts running `bundle update woods` will pick up the fixed `mcp` release automatically; Gemfile.lock pins on older `mcp` versions need to be regenerated. No API change required in host code.
- **Console MCP re-enabled behind a five-layer defense-in-depth stack.** The feature was previously disabled at its entry points after an audit flagged a Stripe Connect credential leak via the `authorizations` EAV table. It now ships gated on a new `console_mcp_enabled` config flag (default `false`) and runs through five independent safety layers, so a single misconfigured layer cannot leak secrets:
  - **Layer 0 — feature gate.** `exe/woods-console-mcp`, `exe/woods-console`, and `Woods::Console::RackMiddleware` all short-circuit with a helpful "disabled" notice (stderr + exit 1 for stdio, `410 Gone` with JSON body for HTTP) when `Woods.configuration.console_mcp_enabled` is false. Hosts that have mounted the middleware see no change in behavior until they opt in.
  - **Layer 1 — blocked tables (`console_blocked_tables`).** Rejects a tool call at dispatch time — before the executor is invoked — when any `:model`, `:table`, or `:sql` argument resolves to a configured blocked table. Built on `Woods::Console::TableGate`. Embedded transports now pass a `model_tables` registry so model-scoped tools (`console_find`, `console_sample`, etc.) can resolve model names to their tables without a database round-trip.
  - **Layer 2 — credential scanner.** `Woods::Console::CredentialScanner` walks the final response tree and replaces credential-shaped substrings (Stripe `sk_live_*` / `sk_test_*`, AWS `AKIA*`, GitHub `ghp_*` / `github_pat_*`, GCP service-account private keys, generic high-entropy tokens) with `[REDACTED]`. This catches leaks regardless of where the value landed in the response shape — a row, a sub-hash, a positional array — and regardless of whether the column name looked sensitive. Individual rules can be disabled per-deployment via `console_disabled_scanner_patterns` (array of pattern symbols). Pass `%i[all]` to disable the scanner entirely.
  - **Layer 3 — column + EAV redaction (`console_redacted_columns`, `console_redacted_key_values`).** Identity-based redaction for columns and key/value rows. Preserved verbatim from the prior release. See the two entries below for the shape-aware descent logic and EAV pattern contract.
  - **Layer 4 — SqlValidator deny-list + SafeContext rollback.** Unchanged from prior releases. `console_sql` still rejects DML/DDL at the string level before any database interaction, and every request runs inside a transaction that is always rolled back.
  - **Observability.** Layer 1 rejections emit a `console.table_gate.rejected` structured log line (level `warn`, includes tool name and model). Layer 2 hits emit `console.credential_scan.hits` with per-pattern counts, so operators can see when the net caught something rather than relying on in-band MCP response metadata. The logger is pluggable through `Woods::Observability::StructuredLogger` — operator logging pipelines can consume it without parsing the MCP wire format.
  - **Upgrade path.** Hosts running on the disabled release that mounted `Woods::Console::RackMiddleware`: set `config.console_mcp_enabled = true` in your Woods initializer once you've configured the layers that apply to your threat model. The flag is opt-in by design — no host automatically re-enables the feature on upgrade. See `docs/CONSOLE_MCP_SETUP.md` for the full posture walkthrough and per-layer tuning guidance.
  - **Scope.** The Index MCP server (`woods-mcp`, `woods-mcp-http`) and every extraction workflow remain unaffected — they were never in scope for the audit and ship unchanged.

- **`console_redacted_columns` now covers every tool that returns row data.** Redaction previously only walked top-level hash keys, so `console_sample`, `console_recent`, `console_find`, `console_pluck`, `console_sql`, and `console_query` returned configured credential columns in the clear — records were nested under `records` / `record`, and rows were positional arrays under `rows` / `values`. The server-level redaction pass is now shape-aware: it descends into `record` / `records` hashes and uses the `columns` header to redact positional rows. `console_pluck` now also includes a `columns` field in its response so positional redaction can key off of it. Affects every transport (stdio, Rack, bridge).
- **`console_redacted_key_values` for EAV (key-value) credential storage.** Column-name redaction cannot protect tables that store sensitive values in a generically named column (e.g. a Stripe Connect `authorizations` row of `{key: "stripe_access_token", value: "sk_live_..."}`): adding `value` to `console_redacted_columns` over-redacts every unrelated row. The new `console_redacted_key_values` config accepts one or more `{key_column:, value_column:, sensitive_keys: []}` patterns — when a row's `key_column` cell matches one of `sensitive_keys`, the same row's `value_column` cell is replaced with `[REDACTED]`. Applies across every response shape (`record`, `records`, positional `rows` / `values`) and every transport. Empty by default — configure it in `Woods.configure` to cover the EAV credential tables specific to your app.
- **TableGate now resolves `joins:` and `association:` arguments through model reflections.** `console_query` (via `joins:`) and `console_association_count` (via `association:`) previously bypassed Layer 1 entirely — an agent could reach `authorizations` rows by joining through a non-blocked model. The gate now accepts a `model_reflections` registry (association name → target table, built at boot from `reflect_on_all_associations`) and rejects any join or association whose target is on `console_blocked_tables`. Polymorphic and reflection-raising associations are skipped gracefully. Exposed via new `TableGate#check_joins!` and `#check_association!` entry points.
- **TableGate now catches ANSI-89 comma-joins.** `SELECT * FROM users, authorizations WHERE …` previously slipped past the gate because the old regex only matched the first identifier after `FROM` and explicit `JOIN` tokens. The gate now walks every `FROM` clause, splits on top-level commas (parenthesis-depth aware, so subqueries don't mislead it), and rejects a blocked table in any position of the list. Case, schema prefix, and quoted identifiers (`"authorizations"`, `` `authorizations` ``) are all handled.
- **TableGate now catches blocked tables inside CTE bodies, UNION branches, and FROM-clause subqueries.** The non-greedy `FROM_CLAUSE` regex previously terminated on `WHERE`/`JOIN`/`;`/`)` — but not on a nested `FROM` — so `SELECT * FROM (SELECT * FROM authorizations) AS a`, `WITH a AS (SELECT * FROM authorizations) SELECT * FROM a`, and `SELECT id FROM users UNION SELECT id FROM authorizations` would consume the outer clause and never re-scan the inner table. Treating `\bFROM\b` as a terminator makes every `FROM` occurrence its own independent `.scan` match, closing the H-3 bypass. Specs cover all three shapes.
- **Safer-by-default column redaction list.** `console_redacted_columns` previously defaulted to `[]`, so a host that enabled Console MCP without configuring Layer 3 got zero column redaction. The gem now seeds `console_redacted_columns` with a curated list of ~30 credential columns that appear across Devise, Doorkeeper, Rodauth, has_secure_password, devise-two-factor, and hand-rolled auth code: `password`, `password_digest`, `encrypted_password`, `crypted_password`, `salt`, `otp_secret`, `encrypted_otp_secret`, `two_factor_secret`, `backup_codes`, `reset_password_token`, `confirmation_token`, `unlock_token`, `remember_token`, `invitation_token`, `access_token`, `refresh_token`, `auth_token`, `api_token`, `api_key`, `bearer_token`, `client_secret`, `webhook_secret`, `signing_secret`, `session_secret`, `private_key`, `encrypted_private_key`, `key_hash`, `token`, `secret`, plus `password_salt`/`consumed_timestep`. Exposed via `Woods::DEFAULT_CONSOLE_REDACTED_COLUMNS` so hosts can extend (`Woods::DEFAULT_CONSOLE_REDACTED_COLUMNS + %w[extra]`) or override (`%w[only these]`). Intentionally excludes `key` (ActiveStorage blob keys, EAV key columns) and PII columns (org-specific compliance).
- **CredentialScanner ships with 8 additional gateway patterns.** The Layer 2 content scanner now catches `github_pat_` fine-grained PATs, SendGrid API keys (`SG.xxx.yyy`), Mailgun API keys (`key-<32 hex>`), Anthropic API keys (`sk-ant-api**-***`), OpenAI API keys (`sk-` and `sk-proj-`), Shopify access tokens (`shpat_`, `shpca_`, `shpss_`, `shppa_`), Square access tokens (`sq0xxx-***`), and PayPal access tokens (`access_token$production$…$…`). Pattern order is specific-before-generic so Anthropic hits increment `:anthropic_api_key` rather than falling through to `:openai_api_key`. Total active patterns: 17.
- **TableGate now strips PostgreSQL dollar-quoted literals before scanning.** `SELECT $tag$FROM authorizations$tag$ …` would previously trigger a false match on the literal's contents; the gate now collapses `$…$…$…$` and `$tag$…$tag$` pairs to an empty string in the same pre-scan pass as SQL comments and single-quoted strings. Stripping order matters: dollar-quotes are removed before single-quotes so a stray apostrophe inside a dollar-quoted literal cannot fool the single-quote scanner.
- **One-time observability warning when the structured logger fails.** `Woods::Console::Server` previously swallowed every `StructuredLogger` exception silently — an operator misconfiguring the log sink would see no signal that Layer 1 rejections and Layer 2 hits were being lost. The first failure now prints a single `[woods-console]` warning to stderr naming the exception class and message; subsequent failures remain silent so a broken sink cannot flood the log. Behavior on a working logger is unchanged.
- **Credential scanner docstring uses an obvious placeholder.** The `@example` block in `Woods::Console::CredentialScanner` previously contained a Stripe-shaped value that matched its own pattern. Replaced with a clearly synthetic example so the doc cannot be mistaken for a real token during audits.
- **TableGate now catches blocked tables written as quoted schema-qualified identifiers.** `SELECT * FROM "public"."authorizations"` and `` SELECT * FROM `app`.`authorizations` `` previously slipped past Layer 1 because the regex captured only the first quoted segment (`"public"`) and the second (`"authorizations"`) was discarded. Both `LEAD_IDENT` and `JOIN_REFERENCE` now capture an optional quoted-schema prefix separately, and the joined `schema.table` form is passed to `#blocked?` so a configured entry of either `"authorizations"` (bare) or `"public.authorizations"` (qualified) matches as the operator expects. Closes a TableGate bypass on PostgreSQL and MySQL.
- **TableGate now recognizes MySQL `STRAIGHT_JOIN` as a join keyword.** `SELECT * FROM users STRAIGHT_JOIN authorizations …` previously slipped past Layer 1 because the `\bJOIN` boundary in `JOIN_REFERENCE` doesn't fire inside the `STRAIGHT_JOIN` token (the `_J` boundary is between two word characters). The join scanner now matches `\b(?:STRAIGHT_)?JOIN`, and `STRAIGHT_JOIN` is added to the `FROM_CLAUSE` terminator alternation so the FROM clause stops before it instead of swallowing the joined table. Closes a TableGate bypass on MySQL.
- **`blocked_tables` now treats schema-qualified entries symmetrically.** Configuring `blocked_tables: ["audit.authorizations"]` previously matched nothing because `#blocked?` schema-stripped *incoming* identifiers but never the configured set. Bare entries (`"authorizations"`) continue to behave as a wildcard across every schema; schema-qualified entries (`"audit.authorizations"`) now match only references that carry the same schema prefix — including quoted variants `"audit"."authorizations"` and `` `audit`.`authorizations` ``. A reference to `public.authorizations` is *not* blocked when only `audit.authorizations` is on the list, so operators can scope blocks to a specific schema.
- **TableGate now catches blocked tables behind PostgreSQL `FROM ONLY` and mixed-quoting schema prefixes.** `FROM ONLY authorizations` and `JOIN ONLY authorizations` previously evaded Layer 1 because the `ONLY` inheritance opt-out keyword sat between the join keyword and the table identifier — the regex captured `ONLY` as the table name and the actual table was discarded. Mixed-quoting forms `FROM public."authorizations"` and `` JOIN `app`."authorizations" `` slipped past for the same reason in reverse: the schema-prefix branch in `LEAD_IDENT` and `JOIN_REFERENCE` only recognized fully quoted (`"public"."authorizations"`) or fully bare (`public.authorizations`) prefixes, so a bare-then-quoted combination fell through to the table-only branch and the schema chunk hid the identifier. `JOIN_REFERENCE` now consumes an optional `(?:ONLY\s+)?` after the join keyword and adds a `(?<jschema_bare>\w+)` alternative; `LEAD_IDENT` strips a leading `ONLY ` via the new `ONLY_PREFIX` constant before matching and adds a `(?<schema_bare>\w+)` alternative. Closes two more TableGate bypasses on PostgreSQL and MySQL.
- **SafeContext statement timeout is now transaction-scoped on PostgreSQL.** The previous `SET statement_timeout = '5000ms'` was a session-level setting that survived the rolled-back transaction and bled into the next consumer of the pooled connection — a host app web request or background job picking up the same connection would inherit the Console MCP timeout. Switched to `SET LOCAL statement_timeout` so the value is scoped to the surrounding transaction and discarded on rollback (which `SafeContext` always does). MySQL's `SET max_execution_time` is left as-is — it already applies only to the next SELECT and doesn't need a `LOCAL` equivalent.
- **SafeContext now leases a fresh connection from the pool per request.** Construction-time connection capture (`SafeContext.new(connection: ActiveRecord::Base.connection)`) reused the same connection across every Console MCP request for the lifetime of the embedded server, defeating the point of `with_connection` and risking cross-request state leakage in multi-DB / sharded hosts. `SafeContext` now accepts an optional `pool:` kwarg; when set, every `#execute` call wraps the body in `pool.with_connection { |conn| … }` so the connection is leased for the duration of the rolled-back transaction and returned immediately after. The leased connection is published to `Thread.current[:woods_console_leased_connection]` so dispatch handlers (`EmbeddedExecutor#active_connection`) thread it through without re-leasing. The `connection:` form remains for tests and callers managing their own lifecycle. Resolves the `WOODS-CONSOLE-PERREQ-CONN` follow-up tracked alongside the Rails 8.0 deprecation fix below.
- **`Woods::Console::EvalGuard` — parse-time refusal layer for `console_eval`.** A new checked-method class that walks the normalized `Woods::Ast::Parser` tree of every proposed eval payload and raises `ForbiddenExpressionError` when the snippet reaches a credential or reflection escape. Hardcoded denials (no DSL) cover `Rails.application.credentials.*`, `Rails.application.secrets.*`, `Rails::Secrets.*`, `Devise.secret_key`, every `ENV` form (`ENV['x']`, `ENV.fetch`, bare `ENV`), reflection escapes (`eval`, `instance_eval`, `class_eval`, `module_eval`, `send`, `public_send`, `const_get`, `binding`), and credential-file reads (`File.read` / `IO.read` / `Pathname.new` whose argument source contains `master.key`, `credentials.yml.enc`, `credentials/`, `secrets.yml`, `secrets.yml.enc`). Refuses on parse failure too — a payload that won't parse can't be reasoned about. Adds `prism ~> 1.4` as a runtime dependency (stdlib on Ruby 3.3+, gem on 3.0–3.2) so the AST path is available across the support matrix.
- **`EvalGuard` is now wired into `console_eval` dispatch.** `Woods::Console::Server.define_eval` instantiates an `EvalGuard` (gated on a new `console_credential_defense_enabled` config flag, default `true`) and passes it to `Tools::Tier4.console_eval` as `guard:`. Forbidden payloads raise `ForbiddenExpressionError` *before* the bridge request is built, and `define_console_tool` now rescues that alongside `SqlValidationError` so the LLM sees a clean MCP error response (`error: true`, message in `text`) instead of a transport-level exception. Hosts can opt out by setting `config.console_credential_defense_enabled = false` in their Woods initializer if the parse-time layer ever interferes with a legitimate workflow — the bridge-side enforcement remains in place either way.
- **`Woods::Console::CredentialIndex` — boot-time index of the host app's actual secrets.** A new value object that walks `Rails.application.credentials.config` once at server boot, collects every string leaf with length ≥ 12, and holds them in a frozen `Set` plus a precompiled `Regexp.union` for one-pass `gsub` substitution. The pattern-based `CredentialScanner` only catches *known credential shapes*; this index closes the gap for hand-rolled HMAC secrets, Twilio auth tokens, third-party webhook signing keys, and any other value whose format the scanner doesn't recognize but whose exact contents Rails already knows. `match?(str)`, `redact(str)`, and `empty?` are the only public API surface. `.build(rails_app:)` catches `ActiveSupport::EncryptedConfiguration::MissingKeyError`, `ActiveSupport::EncryptedFile::MissingKeyError`, and `ActiveSupport::MessageEncryptor::InvalidMessage` *by class name* (no constant references) so apps without `config/master.key` still boot — the index just stays empty and the other defense layers continue to apply.
- **CredentialScanner ships with 13 additional Tier 1 gateway patterns.** Layer 2 now catches Stripe Connect account IDs (`acct_*` — PII per Stripe ToS), Klaviyo private API keys (bare `pk_<34 alnum>`, which previously slipped past the Stripe publishable regex and grant full Klaviyo tenant access), Salesforce session/access tokens (`00D<15-org-id>!<base64 payload>`), LaunchDarkly SDK keys (`sdk-<UUID>`) and mobile keys (`mob-<UUID>`), HubSpot private app tokens (`pat-<region>-<UUID>`), Brevo API keys (`xkeysib-<64 hex>-<16 alnum>`) and SMTP keys (`xsmtpsib-…`), Kit (ConvertKit) API keys (`kit_*`), and three Twilio identifier shapes (`AC` account SIDs, `SK` API key SIDs, `VA` Verify service SIDs). Also extends the existing `shopify_access_token` alternation with `shprt_` (refresh) and `shpua_` (user-access) prefixes, both previously missed. Order is specific-before-generic — the Klaviyo regex sits after `stripe_publishable_key` so a real `pk_live_*` Stripe key still increments `:stripe_publishable_key` rather than falling through to `:klaviyo_private_key`. Total active patterns: 30 (was 17). Closes documented critical misses from the credential-leakage research brief.
- **`CredentialIndex` is now wired into `CredentialScanner` and the Console MCP server.** `CredentialScanner.new` accepts an optional `secret_index:` kwarg; when set, every scanned string runs through the index *before* the shape-pattern pass, and matched substrings are replaced with `[REDACTED:credential]` (a marker distinct from the pattern scanner's `[REDACTED]` so audit output can tell which layer caught a leak). Counts emit under a new `:credential_index` key alongside the per-pattern counters. `Woods::Console::Server.build_response_context` lazy-builds the index from `Rails.application` whenever `console_credential_defense_enabled` is true and a Rails application is reachable — non-Rails specs and CI environments without a `master.key` continue to work unchanged. Multi-DB / sharded hosts are explicitly out of scope: the index reflects only the credentials available to the Rails process that boots the Console MCP server. Use Layer 3 (`console_redacted_columns` / `console_redacted_key_values`) for credentials stored in a separate database.

### Changed

- **`console_credential_scanning_enabled` removed; `:all` sentinel in `console_disabled_scanner_patterns` takes its place.** The boolean flag added earlier on this unreleased branch is gone — one knob instead of two, no divergent ways to turn off the same layer. Hosts that want the scanner fully disabled now set `config.console_disabled_scanner_patterns = %i[all]`; per-pattern opt-outs continue to work as before (`%i[stripe_publishable_key]`, etc.). No migration needed for anyone on v1.2.0 — the flag never shipped. `Woods::Console::Server.build_response_context` skips constructing the scanner entirely when `:all` is present, so there's no per-response overhead from the disabled path.
- **`Woods::Console::ResponseContext` is now a Parameter Object + Null Object.** Previously a plain `Struct` data-bag, `ResponseContext` now exposes tell-don't-ask commands — `enforce!(args)`, `redact(result)`, `scan(value)`, `present?` — that bundle the three response-safety layers the Console MCP server threads through every tool call. `.build` returns a `NullResponseContext` singleton (same public surface, no-op bodies) when every layer is absent, so dispatch sites no longer need `ctx&.` safe-navigation chains. The column + EAV redaction logic moves to a new `Woods::Console::Redactor` module — pure, stateless, and unit-testable without constructing a server. `Server#send_to_bridge`, `#scan_for_credentials`, and the tool-dispatch block lose three `ctx&.<layer>` guards and ~80 lines of inline redaction plumbing. No behavior change; the server's `apply_redaction` class-level entry point is retained as a thin delegate to `Redactor.apply` so existing spec calls still work.
- **`Woods::Console::DispatchPipeline` owns the per-tool dispatch flow.** The integer coercion, Layer 1 gate enforcement, bridge/executor send, Layer 3 redaction, Layer 2 credential scanning, and MCP response rendering that previously lived inline in `Server.register` — wired together through four `method(:send_to_bridge)`-style captures closing over module-level methods — now live on a single per-tool object. Each `define_tool` block is a one-liner that calls `pipeline.call(args)`. Table-gate rejection and credential-scan-hit logging happen inside the pipeline against a pluggable `logger:` (the `StructuredLogger` in production). No behavior change; the refactor collapses the server's dispatch surface enough to make the pipeline a first-class thing to test — see `spec/console/dispatch_pipeline_spec.rb`.
- **Console `check_*!` / `validate_*!` / `request_confirmation` / `EvalGuard#check!` methods are now commands, not predicates.** Per Avdi Grimm's Confident Ruby guidance, bang methods that enforce a precondition should either complete or raise — they shouldn't return a truthy value callers are tempted to branch on. `TableGate#check_sql!`, `#check_table!`, `#check_joins!`, `#check_association!`, `SqlValidator#validate!`, `ModelValidator#validate_columns!`, `Confirmation#request_confirmation`, and `EvalGuard#check!` now return `nil` on success (unchanged raise behavior on failure). Removed the eight `# rubocop:disable Naming/PredicateMethod` pragmas that were silencing the cop. Specs that asserted `.to be(true)` on return values have been rewritten to use `expect { … }.not_to raise_error`. Internal callers already used these for side effects only — no behavioral change.

- **`CredentialScanner#walk` now scans Hash keys as well as values.** Previously, only Hash values were checked for credential shapes; keys were passed through untouched. In EAV row shapes where the key column itself carries the credential name (e.g. `{"sk_live_51..." => "some_value"}`), a credential-shaped key would slip through Layer 2. The scanner now coerces each key to String, runs the pattern and index pass, and restores the original key type — a Symbol key that carries a credential shape is emitted as a Symbol after redaction (e.g. `:"[REDACTED]"`); String keys stay Strings; non-String/non-Symbol keys (Integer, etc.) are untouched. Closes backlog item `credential-scanner-hash-keys-not-scanned` (PR #34 review low #5).

- **`CredentialIndex` documents restart-required behavior and exposes a rebuild hook.** The boot-time credential index has always been built once at process start and held for the lifetime of the MCP process — rotating Rails credentials without restarting left the old secrets in the index. This is now documented explicitly in `CredentialIndex.build`'s YARD doc and in `docs/CONSOLE_MCP_SETUP.md`. Two new capabilities close the gap:
  - **`Woods::Console::Server.rebuild_credential_index(rails_app:)`** — rebuilds the index from fresh Rails credentials and hot-swaps it into the active scanner without restarting the process. Returns the new `CredentialIndex`, or `nil` when credential defense is disabled or no server has been built yet. Existing callers of `Server.build` / `Server.build_embedded` are unaffected (additive API, no required signature changes).
  - **Boot-time rotation warning** — at server build time, Woods checks whether any credentials file (`config/credentials.yml.enc`, `config/credentials/<env>.yml.enc`) was modified after the process started. If so, it emits a `console.credential_index.stale` warn-level structured log line (file path, mtime, process start, and a hint). Opt out with `config.console_credential_rotation_warning = false`.
  Closes backlog item `credential-index-rebuild-on-rotation` (PR #34 review low #8).

### Fixed

- **Console MCP middleware boots cleanly on Rails 8.0.** Replaced `ActiveRecord::Base.connection` with `ActiveRecord::Base.connection_pool.with_connection { |conn| … }` in `RackMiddleware#build_embedded_server` and the `EmbeddedExecutor#active_connection` fallback. `ActiveRecord::Base.connection` is deprecated in Rails 7.2 and removed in 8.0; `with_connection` is the supported cross-version API (works 6.1 → 8.x). Single-pool behavior is preserved — converting `SafeContext` to per-request connection acquisition (multi-DB / sharded hosts) is tracked separately as `WOODS-CONSOLE-PERREQ-CONN`.
- **Console renderer no longer collapses row data to `"N items"`.** `ConsoleResponseRenderer#render_hash` was summarizing every Array-valued key to a count, which silently elided the actual data from `console_sql`, `console_query`, `console_pluck`, `console_sample`, `console_recent`, and `console_find` responses — the MCP payload carried the rows, but the rendered text agents see only named the shape. Array values now recurse through `render_array` (Array<Hash> → Markdown table, scalar array → bullet list). When `rows` or `values` appears alongside a sibling `columns` array, the renderer emits a positional Markdown table using the columns as headers so sql / query / pluck output is scannable. Metadata-shaped responses (`count`, `aggregate`, `schema`, etc.) are unchanged.
- **MCP `search` tool no longer destroys regex patterns.** `index_reader` was wrapping queries in `Regexp.escape`, turning `User|Account` into a literal-only match. Now compiles raw with `IGNORECASE` and falls back to the escaped form only on `RegexpError`.
- **Auto-detect Ollama probe reliability.** The bootstrapper now probes `GET /api/tags` (the documented list-models endpoint) instead of `HEAD /`, which returned 404 on some Ollama versions. Any non-5xx response now marks Ollama as reachable.
- **`WOODS_SEARCH_MAX_SCAN=""` no longer disables phase-2 search.** Empty and whitespace-only values fall back to the default cap of 500 instead of coercing to 0.
- **Self-describing error for unsupported tools in embedded mode.** `console_sql` / `console_query` rejections now point at `embedded_read_tools: true` and the setup doc. Other Tier 2–4 rejections still point at the bridge architecture. Replaces the generic "Not yet implemented in embedded mode" message.
- **`console_embedded_read_tools` configuration flag.** Flows through `Woods.configure` to both the Rack middleware (Option C) and the stdio transports (Options A and B) — previously only the Rack mount accepted `embedded_read_tools:` directly, so stdio deployments had no way to unlock `console_sql` / `console_query` without patching the executable.

### Added

- **Ollama auto-detection in the MCP bootstrapper.** When no embedding provider is configured and no `OPENAI_API_KEY` is present, the bootstrapper probes `OLLAMA_BASE_URL` (default `http://localhost:11434`) and auto-enables semantic search if reachable. A one-line STDERR banner at startup reports the active provider.
- **`WOODS_SEARCH_MAX_SCAN` env var.** Caps phase-2 scan volume during `search`. Default 500.
- **Ransack-style scope predicates** for console data tools — `scope` hashes in `console_count`, `console_sample`, `console_pluck`, `console_aggregate`, `console_association_count`, and `console_recent` now accept suffixed keys (`_eq`, `_not_eq`, `_gt`, `_gteq`, `_lt`, `_lteq`, `_in`, `_not_in`, `_null`, `_not_null`, `_present`, `_blank`, `_matches`). Column names are validated before Arel predicates are built — no string interpolation, no SQL injection surface.
- **`count` function in `console_aggregate`** — the `column` argument is optional when `function: "count"`, making it easy to count rows matching a scope in a single tool call.
- **`embedded_read_tools` flag** on `Woods::Console::RackMiddleware` — opts `console_sql` and `console_query` into the embedded executor, with `SqlValidator` + `SafeContext` rollback + per-request connection pooling enforcing read-only safety.
- **MCP worktree setup guide** (`docs/MCP_WORKTREE_SETUP.md`) — multi-worktree MCP configuration for simultaneous Claude Code sessions across branches.
- **`pg_query` spike doc** (`docs/PG_QUERY_SPIKE.md`) — evaluation of an optional `pg_query`-backed AST identifier extractor alongside the existing regex `SqlTableScanner`. PostgreSQL hosts that opt into the gem would get AST-grade table extraction; MySQL and gem-less hosts continue on the regex path unchanged. Design-only — no implementation yet.

### Changed

- **MCP `search` response shape.** `search` now returns `{ results: [...], note?: String, partial?: Boolean }` instead of a bare `Array`. `note` flags broad patterns (>50% of a directory matched). `partial: true` indicates the phase-2 scan cap was reached — set `WOODS_SEARCH_MAX_SCAN` to raise it.
- **MCP `search` and `codebase_retrieve` descriptions** rewritten in Figma-MCP style (purpose → example → returns → when to use alternatives → gotchas). Fallback message for `codebase_retrieve` now includes exact fix commands.
- **Scope tool descriptions** updated to reference the supported predicate suffixes, so agents discover the richer filtering surface without reading the cookbook.
- **Tool descriptions for `console_sql` and `console_query`** rewritten in Figma-MCP-style (purpose → safety → requirement → alternatives) so agents understand when to reach for each and how to enable them.
- **Docs:** `docs/CONSOLE_MCP_SETUP.md` now covers `embedded_read_tools: true` as an alternative to switching to the bridge architecture, and the Troubleshooting entry for Tier 2–4 tools distinguishes the two read tools from everything else.

### Documentation

- **MySQL vector-pairing constraint surfaced where readers actually hit it** (#83 docs subset, PR #122). `docs/BACKEND_MATRIX.md` gains a "Database compatibility" subsection at the top of `## Vector Stores` with a MySQL-first table mapping primary database → supported vector stores, and a one-paragraph explanation of why MySQL stacks must pair with Qdrant / Pinecone / FAISS. `docs/TROUBLESHOOTING.md` gains "Configuring vector search on MySQL" under Embedding Problems, showing the MySQL + Qdrant initializer first and the Postgres + pgvector equivalent below for contrast. The `:mysql_qdrant` preset and dedicated integration spec from #83 remain open as post-1.3.0 follow-ups.

### Dependencies

- **Runtime gems added.**
  - `msgpack` (`>= 1.5`) — required for the `WMD1` streaming metadata snapshot format introduced by the Persistence & Bootstrap arc. Only loaded on the Snapshotter's metadata path; pgvector / Qdrant users don't pay the load cost.
  - `prism` (`~> 1.4`) — backs `Woods::Console::EvalGuard`'s AST inspection. Ships in stdlib on Ruby 3.3+; the gem dependency guarantees the Prism path on 3.0–3.2 so the guard's behavior stays consistent across the support matrix.
- **Runtime gem version constraint tightened.**
  - `mcp`: `~> 0.6` → `>= 0.9.2, < 1.0` (CVE-2026-33946 HIGH; see `### Security` above).
- **GitHub Actions bumps.**
  - `ruby/setup-ruby` 1.295.0 → 1.307.0 (PRs #91 + #121).
  - `softprops/action-gh-release` 2.2.2 → 3.0.0 (PR #21 — Node 24 runtime; GitHub-hosted runners support this today).
  - `rubygems/configure-rubygems-credentials` 1.0.0 → 2.0.0 (PR #120 — internal-only changes, no `with:` keys affected).

## [1.2.0] - 2026-03-27

### Added

- **Unblocked Documents API exporter** — sync extraction data to an Unblocked collection for code review and Q&A context
  - `Woods::Unblocked::Client` — REST client with retry and daily budget rate limiting
  - `Woods::Unblocked::DocumentBuilder` — type-specific Markdown formatters optimized for review context (blast radius, entry points, associations, side effects)
  - `Woods::Unblocked::Exporter` — full/partial sync orchestrator with priority ordering
  - `Woods::Unblocked::RateLimiter` — daily budget tracking (1000 calls/day)
  - New rake tasks: `woods:unblocked_sync` (alias: `woods:relay`)
  - New config: `unblocked_api_token`, `unblocked_collection_id`, `unblocked_repo_url`
  - Integration guide: `docs/UNBLOCKED_INTEGRATION.md`
- **Domain cluster detection** in `GraphAnalyzer` — groups code units into semantic domains using namespace prefixes and graph connectivity
  - `GraphAnalyzer#domain_clusters` — hybrid namespace + graph clustering with hub identification, entry point detection, and boundary edge mapping
  - New MCP tool: `domain_clusters` with `min_size` and `types` filters
  - New renderer: `render_domain_clusters` in MarkdownRenderer

## [0.3.1] - 2026-03-04

### Fixed

- **Gemspec version** now reads from `version.rb` instead of being hardcoded — prevents version mismatch during gem builds
- **Release workflow** replaced `rake release` (fails on tag-triggered detached HEAD) with `gem build` + `gem push`

## [0.3.0] - 2026-03-04

### Added

- **Redis/SolidCache caching layer** for retrieval pipeline with TTL, namespace isolation, and nil-caching
- **Engine classification** — engines tagged as `:framework` or `:application` based on install path (handles Docker vendor paths)
- **Graph analysis staleness tracking** — `generated_at` timestamp and `graph_sha` for detecting stale analysis
- **Docker setup guide** (`docs/DOCKER_SETUP.md`) — split architecture, volume mounts, bridge mode, troubleshooting
- **Context7 documentation suite** — 10 new user-facing docs optimized for AI retrieval: FAQ, Troubleshooting, Architecture, Extractor Reference, WHY Woods, MCP Tool Cookbook, and 3 Context7 skills
- **`context7.json`** configuration for controlling Context7 indexing scope

### Fixed

- **Vendor path leak** in source file resolution across 9 extractors — framework gems under `vendor/bundle` no longer produce empty source
- **Prism cross-version compatibility** — handle API differences between Prism versions
- **`schema_sha`** now supports `db/structure.sql` fallback (not just `db/schema.rb`)
- **ViewComponent extractor** skips framework-internal components with no resolvable source file
- **HTTP connection reuse** and retry handling in embedding providers
- **DependencyGraph `to_h`** returns a dup to prevent cache pollution
- **MCP tool counts** corrected across all documentation (27 index / 31 console)
- **TROUBLESHOOTING.md** corrected: `config.extractors` controls retrieval scope, not which extractors run

### Changed

- **README streamlined** from 620 to 325 lines — added Quick Start, Documentation table; removed verbose sections in favor of links to dedicated docs
- **Internal rake tasks** (`retrieve`, `self_analyze`) hidden from `rails -T`
- **Estimated tokens memoization** removed to prevent stale values after source changes
- **Simplification sweep** — dead code removal, shared helper extraction, bug fixes across caching and retrieval layers

### Performance

- Critical hotspots fixed across extraction, storage, and retrieval pipelines
- `fetch_key` optimization for falsy value handling in cache layer

## [0.2.1] - 2026-02-19

### Changed

- Switch release workflow to RubyGems trusted publishing

## [0.2.0] - 2026-02-19

### Added

- **Embedded console MCP server** for zero-config Rails querying (no bridge process needed)
- **Console MCP setup guide** (`docs/CONSOLE_MCP_SETUP.md`) — stdio, Docker, HTTP/Rack, SSH bridge options
- **CODEOWNERS** and issue template configuration

### Fixed

- MCP gem compatibility and symbol key handling in embedded executor
- Duplicate URI warning in gemspec

## [0.1.0] - 2026-02-18

### Added

- **Extraction layer** with 13 extractors: Model, Controller, Service, Job, Mailer, Phlex, ViewComponent, GraphQL, Serializer, Manager, Policy, Validator, RailsSource
- **Dependency graph** with PageRank scoring and GraphAnalyzer (orphans, hubs, cycles, bridges)
- **Storage interfaces** with InMemory, SQLite, Pgvector, and Qdrant adapters
- **Embedding pipeline** with OpenAI and Ollama providers, TextPreparer, resumable Indexer
- **Semantic chunking** with type-aware splitting (model sections, controller per-action)
- **Context formatting** adapters for Claude, GPT, generic LLMs, and humans
- **Retrieval pipeline** with QueryClassifier, SearchExecutor, RRF Ranker, ContextAssembler
- **Retriever orchestrator** with degradation tiers and RetrievalTrace
- **Schema management** with versioned migrations and Rails generators
- **Observability** with ActiveSupport::Notifications instrumentation, structured logging, health checks
- **Resilience** with CircuitBreaker, RetryableProvider, IndexValidator
- **MCP Index Server** (21 tools) for AI agent codebase retrieval
- **Console MCP Server** (31 tools across 4 tiers) for live Rails data access
- **AST layer** with Prism adapter for method extraction and call site analysis
- **RubyAnalyzer** for class, method, and data flow analysis
- **Flow extraction** with FlowAssembler, OperationExtractor, FlowDocument
- **Evaluation harness** with Precision@k, Recall, MRR metrics and baseline comparisons
- **Rake tasks** for extraction, incremental indexing, framework source, validation, stats, evaluation
