---
name: woods-setup
description: Install, upgrade, and first-run-configure the Woods Rails code-intelligence gem — Gemfile entry, generator, extraction, index verification, MCP registration, and the 1.x-to-2.x upgrade path. Use whenever a user wants Woods added to or upgraded in a Rails app, or asks for a runtime-accurate codebase index for AI tools, even without naming Woods' components.
---

# Woods setup

Install a structural Index Server first. Embeddings are a separate opt-in.
The Console MCP server was removed in Woods 2.2.0; never set it up, on any version.
After an upgrade to 2.2.0 or later, an application that enabled the Console stops at boot with the removal message.
Remove its Console settings, client entry, Rack mount and token as the
[clean-up steps](https://github.com/lost-in-the/woods/blob/main/docs/CONSOLE_REMOVED.md#cleaning-up-after-an-upgrade)
describe.

For builds containing #590 (included in Woods 2.1), managed preflight retains
intended bundle settings, project receipts omit the unused user config directory,
and watcher ownership tolerates Git checkout umasks. Check the installed revision
before relying on this. Keep the supporting executable for update/removal before
a permanent downgrade; never delete a receipt to bypass a conflict. Use a private
real directory for plan files when the system temporary path is a symlink. Follow
the [portability guidance](https://github.com/lost-in-the/woods/blob/v2.1.0/docs/AGENT_SETUP.md#managed-claude-code-configuration).

## Managed configuration availability

`woods-agent-config` (#407) is available in Woods `2.0.0.beta3`. First record the
installed version and test `bundle exec woods-agent-config --help` in the
selected application bundle. When supported, use its saved setup/update/remove
plan and explicit client/scope/root selection; apply the reviewed plan within
the user's existing authorization. Do not infer ownership from a server name
or repair edited managed sections by overwriting them. Plans and recovery
journals contain private configuration bytes. See the canonical
[managed configuration runbook](https://github.com/lost-in-the/woods/blob/v2.1.0/docs/AGENT_SETUP.md#managed-claude-code-configuration)
for host/Compose preflight, actual Claude file locations, conflict recovery,
and removal. Preserve manual setup for older installed versions.

For v1-to-v2 upgrades, follow the [migration runbook](https://github.com/lost-in-the/woods/blob/v2.1.0/docs/UPGRADING_TO_2.md).
A clean removes snapshot history inside the output directory as well as generated
index files. Back up consistently and choose whether to retain history before
cleaning. Remove legacy no-op `log_level` and unsafe-eval settings. Set
session-tracer setup in `config/application.rb` before Railtie initialization.

## Preflight

Read repository instructions and preserve unrelated changes. Record:

```bash
git status --short --branch
ruby --version
bundle exec rails --version
bundle info woods 2>/dev/null || true
bundle exec rails runner 'puts Rails.application.class.name'
```

This skill describes the Woods 2.x line; the authoritative minimum version lives in the marketplace entry. Operate only against capabilities the recorded installed version provides, and for an older gem use the documentation on that version's tag. Determine host vs Docker execution, database adapter, migration policy, existing Woods config/tables, and which filesystem context contains the application bundle and `tmp/woods/`.

## Install and inspect

Choose the published version using the canonical
[installation guide](https://github.com/lost-in-the/woods/blob/v2.1.0/docs/GETTING_STARTED.md#1-install-the-gem)
and confirm the selected version on RubyGems. For the 2.1 line, use
`gem "woods", "~> 2.1"` in the development group. Older releases and prereleases
need their matching tag docs; a stable constraint does not select prereleases.
Verify installed capabilities: installing this plugin does not update the gem.
Then run:

```bash
bundle install
bundle exec ruby -rwoods/version -e 'puts Woods::VERSION'
bin/rails generate woods:install
git diff -- config/initializers/woods.rb db/migrate
```

The generator creates `config/initializers/woods.rb` and nothing else; `db/migrate` should show no diff. Woods 2's shipped structural index and storage backends do not use the `woods_units`, `woods_edges`, and `woods_embeddings` application tables, so that legacy migration is written only by `bin/rails generate woods:install --legacy-migration`. Pass the option only when repository history proves an older/custom integration uses those tables, after normal migration authorization and conflict checks. If a checkout still carries a generated migration from an older Woods, propose removing it and obtain approval first.

Do not broadly update gems or overwrite existing configuration.

## Upgrading from 1.x

When the preflight records an installed 1.x version, this is an upgrade, not an install. Woods 2.0 changes observable index identifiers, the publication layout, vector-store reconciliation, and the supported MCP surface, so plan a clean re-index and follow the canonical runbook: [UPGRADING_TO_2.md](https://github.com/lost-in-the/woods/blob/v2.1.0/docs/UPGRADING_TO_2.md).

Before changing the Gemfile: back up any shared or durable index and agree on a rollback window — never upgrade one in place. After `bundle update woods`, run a full `bin/rails woods:extract` (not incremental; the old index is not a valid baseline across the major), then `woods:validate`. With embeddings configured, re-embed from scratch into a store matching the configured model; expect identifier-level churn in anything that consumed 1.x identifiers (exports, saved queries, downstream tooling). Verify MCP clients against the new surface rather than assuming 1.x tool behavior.

## Upgrading from 2.0 to 2.1

Keep the last good generation and establish a [full source-reference baseline](https://github.com/lost-in-the/woods/blob/v2.1.0/docs/INCREMENTAL_EXTRACTION.md#source-reference-baseline-and-upgrades)
with `bin/rails woods:extract` and `bin/rails woods:validate` before resuming
incremental maintenance. Woods 2.1 uses reference-cache format 3. Rebuild
embeddings and exports if stored identifiers changed, then restart MCP to load
the new gem. A reader-only update cannot add edges to an old index. For Git/path
installs, also record the exact revision and loaded gem path.

Woods 2.1 writers also refuse incremental extraction and targeted
refresh of a flat index with a manifest, or a generation manifest naming a
writer major version below 2. Run a full `woods:extract` as the upgrade baseline.
A generation with no writer field can be an early v2 beta; absence alone does
not identify v1. Read compatibility and a successful validation never replace
the required full migration.

## Upgrading from 2.1 to 2.2

Run one full `bin/rails woods:extract` and `bin/rails woods:validate` after
upgrading to Woods `2.2.0` before resuming incremental writes: Woods 2.2
establishes reference-cache format 10 (adding `constant_registry` edges and
`metadata.dynamic_dispatch` hints), extracts application-owned abstract
ActiveRecord base classes, publishes `namespace_files`, and adds tokenized
multi-word search with `offset`/`limit` pagination. Remove any Console MCP
settings before booting (see `woods-console-disable`).

## Optional: mount Woods Map (visual browser explorer)

After `woods:extract` and `woods:validate` succeed, offer the companion
`woods-map` Rails Engine when the user wants a visual browser UI over the
published index (`gem "woods-map", "~> 0.1", group: :development` once
released, guarded by `if defined?(WoodsMap::Engine) && (Rails.env.development? || ENV["WOODS_MAP"] == "1")`
in `config/routes.rb`). Keep remote access fail-closed beyond loopback and
follow the `woods-map` skill for remote auth, guarded initializers,
reverse-proxy origins, and the optional RubyLLM Guide.

## Extract and verify

Structural setup needs no embedding provider:

```bash
bin/rails woods:extract
bin/rails woods:validate
bin/rails woods:stats
```

If extraction fails, reproduce Rails boot and eager loading first. Do not inspect internal payload files when Woods tasks provide the check.

When the installed gem exposes `woods-extract`, use
`bundle exec woods-extract full` for source capture before Rails boots; follow
the [source freshness guide](https://github.com/lost-in-the/woods/blob/v2.1.0/docs/SOURCE_FRESHNESS.md#establish-a-fresh-baseline)
for custom output paths. In Woods 2.1, this
launcher prefers the application's executable `bin/rake` and otherwise uses
`bundle exec rake`. Preserve the application's environment and binstub setup.

Writer-version provenance (#323) is available in Woods `2.0.0.beta3`; check the installed
gem version's release notes before expecting `woods_status.index.woods_version`. When present,
it names the last manifest publisher; `server.version` names the MCP reader.
Missing/null means unknown. A matching version after an incremental run never
replaces a required full upgrade extraction. See [writer provenance](https://github.com/lost-in-the/woods/blob/v2.1.0/docs/PUBLISHED_INDEX.md#manifest-writer-provenance).

From Woods `2.2.0` (check the installed version's release notes), prefer the
path-free entry. For Claude Code, `woods-agent-config setup --client claude
--scope project --root "$PWD" --plan FILE`, then `apply FILE`, writes it (a new
project installation inside a git checkout gets `entry_form: relative`; keep the
receipt out of version control). Otherwise `bin/rails generate woods:install
--mcp-config` writes it to `.mcp.json` (add `--mcp-service app` for a container
launch), never replacing an existing `woods` entry. When the initializer already
exists, add `--skip`, or a non-interactive run overwrites it. One committed file
then works in every checkout and worktree:

```json
{
  "mcpServers": {
    "woods": {
      "type": "stdio",
      "command": "sh",
      "args": ["-c", "if [ -n \"$CLAUDE_PROJECT_DIR\" ]; then cd \"$CLAUDE_PROJECT_DIR\" || exit 1; fi; exec bundle exec woods-mcp-start --checkout --await-index"]
    }
  }
}
```

Before `2.2.0`, or for a client that does not start project servers in the
project directory, configure the Index Server with the application bundle,
absolute app `cwd`, and an index path visible to that process. These forms name
one machine's paths: do not commit them. For a host-installed bundle:

```json
{
  "mcpServers": {
    "woods": {
      "command": "bundle",
      "args": ["exec", "woods-mcp-start", "./tmp/woods"],
      "cwd": "/absolute/path/to/app"
    }
  }
}
```

When Woods is installed only in Docker, launch it through the application service instead:

```json
{
  "mcpServers": {
    "woods": {
      "command": "docker",
      "args": ["compose", "exec", "-T", "app", "bundle", "exec", "woods-mcp", "/app/tmp/woods"],
      "cwd": "/absolute/host/path/to/app"
    }
  }
}
```

For linked worktrees, verify source/index alignment and the extraction's Git
branch and exact SHA. Preserve the complete shared Git layout and select the
worktree-specific directory when using the installed version's `WOODS_GIT_DIR`
override; the shared root selects the primary checkout's HEAD. Follow the
[worktree mount guide](https://github.com/lost-in-the/woods/blob/v2.1.0/docs/TROUBLESHOOTING.md#git-directory-mounts-for-linked-worktrees).

Reconnect and call `woods_status`, then `search`, `lookup`, and `dependents` for a known class.
The normal Index Server has 16 tools (14 in Woods `2.1.0`; `2.2.0` adds `path` and `diagram`).
`codebase_retrieve` requires configured embeddings in semantic mode.
See the lexical capability check below for the opt-in provider-free mode.

Structural readiness alone does not verify semantic retrieval. If that mode is
requested, confirm an embedding run and a useful retrieval result. Readers with
#549 expose `retriever.corpus` counts; check the installed capability before
expecting them. Unknown counts are not zero, and positive counts do not certify
complete embedding coverage. See
[corpus diagnostics](https://github.com/lost-in-the/woods/blob/v2.1.0/docs/RETRIEVAL_GUIDE.md#semantic-corpus-diagnostics).

Offer one automatic-maintenance owner within the setup scope. The managed launcher,
watcher generator, and Puma adapter (#538) are **included in Woods `2.0.0`**.
Record the loaded gem path and revision, then verify `bundle exec woods-watch
--help` and `bin/rails generate woods:watch --help` before using them. Follow the
[managed startup runbook](https://github.com/lost-in-the/woods/blob/v2.1.0/docs/WATCH_DAEMON.md#managed-development-startup):
Puma for simple Rails startup, an explicit verified Foreman command/Procfile, or
the existing external Docker/Grove supervisor. Preview before applying within
existing authorization. Preserve `bin/dev`; never claim an unused Procfile is
active. Keep the portable receipt with generated files and respect edit conflicts.
Puma installation supports the normal default `config/puma.rb` route; an existing
environment-specific file or custom `-C` route needs a different explicit owner.
The #542 guard included in Woods `2.0.0` checks plugin files in the active gem, including Git/path
bundles. Older gems without the plugin skip watcher startup. Existing generated
Puma setups need an explicit `--operation update --mode puma` (preview first) to
upgrade the owned guard in place; repeating setup preserves it. The wrapper and
Foreman entry still require a supporting gem. Remove owned setup before a permanent
downgrade; do not hand-edit the receipt or its managed block.
Run setup in the normal application bundle environment. The #540 fix in Woods `2.0.0`
preserves `BUNDLE_PATH`, `BUNDLE_APP_CONFIG`, and group selection during preflight;
older Git builds may falsely report missing gems. Check the loaded revision
before changing persistent Bundler settings to work around that error.
The #544 fix in Woods `2.0.0` makes generator refusals exit nonzero. Earlier Git builds
can exit zero after printing a refusal; verify the diagnostic and applied setup
before treating their exit status as installation success.
For an interrupted install, use the generator's `--operation recover --pretend`
before applying recovery; preserve journals when concurrent edits block it. The
Rails generator command boots the app first: use the runbook's direct bundled
Ruby recovery helper when an initializer prevents boot.

On older gems, use the raw task only with a restart-capable external supervisor;
do not place it bare in Foreman, where exit 75 stops the whole stack. Use the
application's real Rails task entrypoint without a preceding `environment` task.
Managed mode rejects idle TTL and does not take over conflicting owners. Verify
startup catch-up, an edit, and a planned restart through the existing MCP reader;
for Grove, also verify worktree/source/index alignment. Docker may need polling.
Semantic vectors still need `woods:embed_incremental`; hooks and MCP registration
do not install watcher startup.

Foreign-host heartbeat trust (`WOODS_WATCH_TRUST_FOREIGN_HOST=1`, #321) is available in
Woods `2.0.0.beta3`.
Check the installed gem version against its release notes before offering it;
do not assume installing this plugin upgrades the gem. For a supporting version,
follow [cross-host liveness](https://github.com/lost-in-the/woods/blob/v2.1.0/docs/WATCH_DAEMON.md#cross-host-liveness)
and set the opt-in in each task/MCP reader of a shared container index. Explain
the 15-minute crash-detection delay and preserve one supervisor per daemon.

For slow bind mounts, check whether the installed version documents
`WOODS_WATCH_POLL_INTERVAL` before suggesting it; this setting is available in Woods
`2.0.0.beta3`. Where supported, a positive value such as `2.5` reduces
polling frequency at the cost of detection latency. Use the installed preflight version to select tagged documentation; the
[canonical watch guide](https://github.com/lost-in-the/woods/blob/v2.1.0/docs/WATCH_DAEMON.md)
is pinned to Woods 2.1; use the installed version's tag when it differs.

The plugin ships opt-in refresh and session-start hooks. The expanded refresh
contract (#408) is available in Woods `2.0.0.beta3`: first verify the installed
gem exposes `woods:hook_refresh` through the actual application command. Do not
infer support from the plugin version. With support, edits to standard services,
controllers, jobs, views, concerns, locales, supported tests/lib files, routes,
and packages queue incremental work; boot/config/schema edits request a fresh
full extraction. A live daemon defers without acknowledging the queue. Failed or
deferred events remain under `<output>/hook-pending/` and retry on the next
relevant edit. Inspect `hook.log` before retrying; never delete pending events to
hide a failure. Prefer `woods:watch` for sustained edits because hook coverage
increases Rails boot frequency.

Both hooks require an existing index and `WOODS_HOOKS_ENABLED=1`; disable with
`WOODS_HOOKS_DISABLED=1`. Use `WOODS_HOOK_RAKE="docker compose exec -T app bundle
exec rake"` for a container-only bundle and `WOODS_OUTPUT` for a non-default
index. The host needs Bash and either jq or Ruby, not the application bundle.
The refresh worker's deadline starts after the complete event input has been
collected, validated, and queued; it does not bound input collection. It includes
subsequent batches, but cancelling Docker exec does not prove its container
process stopped. See the [hook deadline and retry contract](https://github.com/lost-in-the/woods/blob/v2.1.0/docs/WATCH_DAEMON.md#hooks-for-agent-sessions).
Source freshness (#405) is available in Woods `2.0.0.beta3`: verify the installed command
exposes `woods:source_status` and `woods-extract` before using it. Supporting
SessionStart hooks check source content and report missing/failed evidence as
unknown; silence does not acknowledge queued refresh work. Follow the [hook guide](https://github.com/lost-in-the/woods/blob/v2.1.0/docs/WATCH_DAEMON.md#hooks-for-agent-sessions)
for transport, retry and custom-root limits.

Woods 2.1 can publish a usable code index with
source freshness `unavailable` when evidence exceeds its serialized-size limit.
Follow `inspect_source_limits` and compare `unavailable.size_bytes` with
`unavailable.limit_bytes`; an identical full extraction cannot shrink it.
An oversized launcher handoff still starts a fresh child but cannot establish
verified preboot capture. Do not label this state current or prescribe repeated
rebuilds. See the [source evidence limits](https://github.com/lost-in-the/woods/blob/v2.1.0/docs/SOURCE_FRESHNESS.md).

## Ask before expanding scope

For pgvector, match the provider output and migration dimensions within 1–2,000. Default `text-embedding-3-large` output (3,072) needs an explicit smaller provider width or another backend; never silently truncate vectors. Early adapter/generator refusal is included in Woods `2.0.0`, so check the installed revision. See the [dimension contract](https://github.com/lost-in-the/woods/blob/v2.1.0/docs/CONFIGURATION_REFERENCE.md#pgvector-postgresql).

Require explicit approval before adding Ollama/OpenAI, pgvector/Qdrant, secrets, live-data access, HTTP transport, or
purge overrides.
The `:local` preset avoids cloud keys but requires the `sqlite3` gem, an installed/running Ollama service, and a pulled
model (`ollama pull nomic-embed-text` by default); `:shared_filesystem` avoids sqlite3 but still uses Ollama.
Do not claim that installing a tokenizer gem establishes exact counts for every model.
Woods 2.1 splits complete prefixed inputs and requests Ollama `truncate: false`; consult the installed embedding guide
and its model-specific limits.

## Handoff

Report the Woods version/revision, branch, files changed, commands/results, index
path, MCP calls verified, semantic retrieval status, and unresolved
risks. For automatic maintenance record the owner, actual startup command,
completed catch-up, observed edit/restart, and worktree verification. Report
refresh hooks, session checks, and context hints separately. Never infer
availability from source schemas or a live process alone.

Canonical runbook: [AGENT_SETUP.md](https://github.com/lost-in-the/woods/blob/v2.1.0/docs/AGENT_SETUP.md).

## Lexical retrieval capability check

Lexical retrieval is available from `2.0.0.beta3`. Before proposing it, verify the installed gem
exposes `Woods::Configuration#retrieval_mode` and its matching guide documents
`WOODS_RETRIEVAL_MODE`. Keep the installed-version preflight; do not infer support
from the plugin version or an unreleased checkout.

When supported and authorized, offer explicit lexical mode for ranked discovery
over extraction output without provider credentials or vectors. Semantic mode
remains the default; setting up embeddings is a separate choice.
See the [retrieval guide](https://github.com/lost-in-the/woods/blob/v2.1.0/docs/RETRIEVAL_GUIDE.md#embedding-free-lexical-retrieval)
for the supported contract, checked against the installed gem version.

## Explicit edit adapters (Woods 2.0.0.beta3; #409)

Check the installed gem exposes `woods:hook_refresh` before enabling hooks.
Claude's registered wrapper covers one documented edit path; OpenCode 1.18.27
has a separate native `.js` registration wrapper importing Woods' shipped
adapter. Its verified patch metadata carries all added/updated/deleted/moved
paths. Keep the complete plugin directory available, preserve opt-in/disable
settings and pending events, and inspect the generation and hook log before
claiming refresh. Unsupported tool shapes and symlink paths need watch or an
explicit extraction. Do not install native client registration without the
user's setup request. Follow [client hooks](https://github.com/lost-in-the/woods/blob/v2.1.0/docs/CLIENT_HOOKS.md).

## Optional context hints

Check installed `bundle exec woods-hook-context --help` before enabling
`WOODS_HOOK_CONTEXT_ENABLED=1`; this capability is available in Woods `2.0.0.beta3` and the
plugin does not upgrade the gem. Context and refresh opt-ins are independent;
`WOODS_HOOKS_DISABLED=1` disables both. Native Claude context is synchronous and
bounded, with served-generation and pre-refresh/unknown labels. Verify candidate
dependents and suggested tests manually; silence is not no impact. Do not clear
refresh queues when optional hints time out. See the canonical
[context guide](https://github.com/lost-in-the/woods/blob/v2.1.0/docs/WATCH_DAEMON.md#optional-bounded-context-hints)
for output/time limits, container root mapping and emitted-hint suppression.

### Security-patch compatibility preflight

Applications remaining on 1.6 should use `1.6.4` and its
[tagged guides](https://github.com/lost-in-the/woods/blob/v1.6.4/docs/README.md),
rather than applying this skill's 2.x setup instructions.

Record the installed version and loaded gem path; also record the locked revision
for Git-sourced builds. Updating the plugin does not update the gem. The 2.0.1
maintenance patch does not include the 2.1 features described in this skill;
continue checking each installed capability.
