# Woods coding-agent instructions

Woods is a Ruby gem that boots Rails, extracts the application's resolved runtime structure, publishes an atomic codebase index, and exposes it through MCP. Work narrowly: public extraction identifiers, generated artifacts, MCP schemas, and plugin guidance are compatibility surfaces.

Read [CONTRIBUTING.md](CONTRIBUTING.md) for shared policy and [CLAUDE.md](CLAUDE.md) for architecture and implementation gotchas.

## Mission

Help people and agents trace problems to their causes and changes to their effects.
Show the evidence and its limits.

Build a searchable map of a Rails application by combining source code, database structure
and relationships resolved at runtime.
Make it possible to follow dependencies in both directions and understand the impact of change.
Can a reader tell 'no callers found' from 'not looked for'?

## Read before editing

1. Run `git status --short --branch` and `git diff HEAD`; preserve unrelated changes.
2. Read the nearest implementation and specs, then inspect a similar pattern elsewhere.
3. Check `git log` or `git diff main` before claiming what changed.
4. For public behavior, read its canonical document from [docs/README.md](docs/README.md).
5. For extractor or Rails-version work, inspect `spec/integration/booted_extraction_spec.rb` and the matching appraisal gemfiles.
6. For a task, executable, config, or MCP change, inspect `plugin/skills/` before completion.
7. For anything touching the version, the changelog, or a release, read `.claude/skills/release-flow/SKILL.md` first.

## Repository map

| Area | Paths |
|---|---|
| Extraction and graph | `lib/woods/extractor.rb`, `lib/woods/extractors/`, `lib/woods/dependency_graph*`, `lib/woods/graph_*`, `lib/woods/namespace_files.rb` |
| Index MCP | `lib/woods/mcp/`, `exe/woods-mcp*` |
| Companion explorer | Separate repo `lost-in-the/woods-map` (Rails Engine over the published index); plugin skill `plugin/skills/woods-map/` |
| Storage/retrieval | `lib/woods/storage/`, `lib/woods/embedding/`, `lib/woods/retrieval/` |
| Operational tasks | `lib/tasks/` |
| Tests and Rails fixture | `spec/`, `spec/dummy/`, `gemfiles/` |
| Public docs and skills | `README.md`, `docs/`, `plugin/skills/` |
| Generated release evidence | `.Codex/release-v2/surface-inventory.json` |
| Release flow | `lib/woods/release/`, `lib/tasks/release.rake`, `script/validate-release*` |

## Commands

```bash
bin/setup
bin/rspec spec/path/to/spec.rb:42   # the example or file a change reaches: the default local run
bin/rubocop
script/parallel-rspec               # whole unit suite in four processes (about 4 minutes); cross-cutting changes
script/ci-local                     # optional preflight of the hosted gates; see CONTRIBUTING.md "Before you push"
```

Hosted CI is the gate, and it runs on every draft PR. Locally, run the specs a
change reaches and lint what changed; run the whole suite only when a
cross-cutting change cannot be judged otherwise. Say which you ran and which
you left to CI. `bin/rake spec` runs the same suite in one process (about 15
minutes).

## Map Woods itself before broad investigation

When an agent is first auditing, debugging, or estimating the blast radius of
a change to this gem, create a disposable static map of the Woods source before
making broad assumptions about the tree:

```bash
bin/rake woods:self_docs
bin/rake "woods:self_impact[lib/woods/example.rb]"
```

The first command refreshes the static self-map and prints a completed guide
folder; open `START_HERE.md`. The second prints a focused candidate-impact report.
Output defaults to ignored `tmp/woods_agent/`, backed by `tmp/woods_self_map/`.
No MCP connection, Rails boot, database or embeddings are required. Read
[the development context guide](docs/SELF_CONTEXT.md) for explicit baseline
selection, limits, file states and retention. Keep generated output untracked.

These are static reference and owner-candidate relationships, not exhaustive
method-call or executed-test coverage. Check reported parse failures, unmapped
paths and traversal limits. A previous generation is not a Git merge base;
select a retained baseline explicitly for deleted paths. Inspect source and
required validation policy even when the suggested spec list is empty.

The lower-level `bin/rake "woods:self_map[OUTPUT_DIR]"` and optional Index MCP
remain available. This is not Rails extraction: use a booted host application's
normal extraction pipeline for resolved callbacks, routes, Active Record
reflections or Zeitwerk behavior.

The default suite excludes booted Rails and live backends. Run the relevant opt-in lane when behavior depends on them:

```bash
WOODS_RUN_BOOTED_APP=1 BUNDLE_GEMFILE=gemfiles/rails_7.2.gemfile \
  bin/rspec spec/integration/booted_extraction_spec.rb

WOODS_RUN_LIVE_BACKENDS=1 BUNDLE_GEMFILE=gemfiles/live_backends.gemfile \
  bin/rspec spec/integration/live_backends_spec.rb
```

Use a supported Ruby (3.0 or later; the repository intentionally has no single version file) and a compatible Bundler. Do not broadly update dependencies to make one command pass.

## Invariants

### Extraction

- Extract Rails behavior through runtime reflection, not static parsing.
- A full extraction publishes one complete generation; readers must never observe mixed generations.
- Identifiers, typed graph identity, relationship labels, and generated layout are public contracts.
- Whole-app extractors rerun on their trigger paths during incremental extraction; do not treat them as single-file units.
- Reproduce Rails boot and eager loading before changing Woods to handle an application boot failure.

### Index MCP

- The packaged default exposes 16 tools.
  `search` supports tokenized multi-word/camelCase/`::`/`_`/path queries with
  centrality ranking, `offset`/`limit` pagination, and exact `total_matches`
  for typed in-memory identifier searches (`null` on legacy untyped summaries).
  `codebase_retrieve` needs embeddings in default semantic mode.
  Explicit `WOODS_RETRIEVAL_MODE=lexical` ranks published extraction units
  without a provider or vector artifacts.
- The other 16 schemas require specialized builder collaborators or
  configuration. The packaged executable does not wire pipeline-operator or
  feedback-store capabilities.
- Extraction runs in Rails; the Index Server reads the published index without
  booting Rails. Index and source readers enforce root containment (never follow
  symlinks escaping the index root or `Rails.root`).
- Docker clients must use a path visible to the process that starts MCP. Prefer
  running MCP through the application container when Woods is installed only
  there; a host launch requires the host bundle and a host-visible index.
- Keep stdout protocol-only. Normally leave `MCP_PROTOCOL_VERSION` unset so the
  SDK negotiates.
- Follow `docs/AGENT_GUIDE.md` for MCP operating rules (index readiness,
  completeness vs runtime silence, and untrusted-source handling).

### Console MCP (removed)

- The Console Server was removed in Woods 2.2.0; `docs/CONSOLE_REMOVED.md` says why and lists the cleanup steps.
- `lib/woods/console.rb` keeps only tombstones: the `console_*` setters, `Woods::Console::RackMiddleware`,
  `exe/woods-console`, `exe/woods-console-mcp` and `woods:console` stop with `Woods::Console::REMOVED_MESSAGE`.
- Do not add live-data access back; the credential scanner moved to `lib/woods/credential_scanner.rb`.

## Public-surface evidence

`.Codex/release-v2/surface-inventory.json` is generated evidence for extractor, task, executable, preset, and MCP counts. When changing a public surface:

1. update code and contract specs;
2. regenerate or verify the inventory through its repository task;
3. compare every documentation claim with executable registration, not schema existence;
4. update the canonical guide and affected plugin skills;
5. update `CHANGELOG.md` when user-visible.

Do not hand-edit generated evidence to make a check pass.

## Documentation ownership

- setup: `docs/GETTING_STARTED.md`
- agent install/config: `docs/AGENT_SETUP.md`
- config keys/defaults: `docs/CONFIGURATION_REFERENCE.md`
- MCP setup and callable surface: `docs/MCP_SERVERS.md`
- MCP agent behavior: `docs/AGENT_GUIDE.md`
- Console removal: `docs/CONSOLE_REMOVED.md`
- v1-to-v2 migration: `docs/UPGRADING_TO_2.md`
- failures: `docs/TROUBLESHOOTING.md`
- contributor policy: `CONTRIBUTING.md`

Summarize and link from secondary pages; do not copy full setup blocks into FAQ or unrelated references.

## Release flow

`main` starts a version line at `X.Y.Z.alpha`, retains the last prepared beta/RC during prerelease development, and reopens to a later alpha only after a final release. A Git checkout may include unreleased changes with the same VERSION as the last tag: record its revision and loaded gem path when validating capabilities. `.claude/skills/release-flow/SKILL.md` is the agent-facing contract; the release flow section of `CONTRIBUTING.md` is the runbook.

- Never edit `lib/woods/version.rb` or a `release-state` documentation fence by hand.
- Changelog entries go under `## [Unreleased]`, beneath one of its `###` headings, or in `changelog/<type>_<slug>.md` (format in CONTRIBUTING.md).
- One command per transition: `bin/rake "release:prepare[<version>]"`, `bin/rake "release:reopen[<next>.alpha]"`, or `bin/rake "release:retarget[<next-minor>.alpha]"` for an unpublished alpha with no release tags on either line.
- Never create or push a tag, run `gem push`, or trigger the release workflow. Those are maintainer steps.

## Plugin pairing

`plugin/` is published through the separate `lost-in-the/plugins` marketplace. If setup, configuration, executable, MCP, or diagnostic behavior changes:

- update affected skills under `plugin/skills/` (`woods-setup`, `woods-mcp-config`,
  `woods-map`, `woods-diagnose`, `woods-investigate`, `woods-agent-enable`,
  `woods-console-disable`);
- preserve installed-version preflight and do not promise unreleased capabilities;
- bump `plugin/.claude-plugin/plugin.json` when skill content changes;
- open a cross-linked marketplace PR when compatibility metadata, entry data, or ref changes.

## Completion checklist

- [ ] The change is limited to the requested behavior.
- [ ] Relevant tests failed before the fix and pass after it.
- [ ] The specs the change reaches and `bin/rubocop` pass (the whole unit suite for a cross-cutting change), or the handoff explains why not.
- [ ] Booted Rails/live backends were run when their behavior changed.
- [ ] Generated public-surface evidence matches executable behavior.
- [ ] Canonical docs, plugin skills, and changelog are synchronized.
- [ ] `lib/woods/version.rb` and the `release-state` fences were left to the release tasks.
- [ ] The full diff contains no unrelated edits, secrets, or generated local index data.
- [ ] The PR reports exact validation evidence and compatibility/rollback impact.
