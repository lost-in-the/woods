---
name: woods-setup
description: >-
  Install, upgrade, or add backends and automatic maintenance to Woods in a Rails app (Gemfile,
  generator, first extraction, validation, MCP registration). Use only when setting up, upgrading,
  or expanding Woods; skip if woods_status already succeeds and you are only investigating code.
---

# Woods setup

Install a structural Index Server first (zero embedding provider or extra services required).
Embeddings, HTTP transport, and Woods Map are separate opt-ins that require explicit user approval.
The Console MCP server was removed in Woods 2.2.0 — never enable or configure it on any version;
if upgrading an app that enabled Console, run `woods-console-disable` first.

## Preflight

Read repository instructions and preserve unrelated changes. Run read-only preflight checks
directly without asking approval; reserve approval for optional backends, HTTP transport,
migrations, or overwriting existing config:

```bash
git status --short --branch
ruby --version
bundle exec rails --version
bundle info woods 2>/dev/null || true
bundle exec rails runner 'puts Rails.application.class.name'
```

Determine before editing:
- whether this is a fresh install or an upgrade (1.x, 2.0, or 2.1 already installed),
- host vs. Docker Compose execution, database adapter, migration policy, and which environment
  holds the application bundle and `tmp/woods/`.

Operate only against capabilities the recorded installed gem provides; installing this plugin
never installs or upgrades Woods.

## 1. Install and generate

Add Woods to the development group in `Gemfile` (confirm the exact RubyGems constraint at
[GETTING_STARTED.md](https://github.com/lost-in-the/woods/blob/v2.2.0/docs/GETTING_STARTED.md#1-install-the-gem);
prereleases require explicit pins):

```ruby
group :development do
  gem "woods", "~> 2.2"
end
```

Install and run the generator without broadly updating unrelated gems or overwriting existing
config:

```bash
bundle install
bundle exec ruby -rwoods/version -e 'puts Woods::VERSION'
bin/rails generate woods:install
git diff -- config/initializers/woods.rb db/migrate
```

`woods:install` creates `config/initializers/woods.rb` and zero migrations. Only pass
`--legacy-migration` if repository history proves a custom integration uses the legacy `woods_*`
tables and the user approves migrations.

## 2. Extract and validate

```bash
bin/rails woods:extract
bin/rails woods:validate
bin/rails woods:stats
```

- When `bundle exec woods-extract full` is available, prefer it for preboot source-freshness
  capture (it runs `bin/rake` when executable, else `bundle exec rake`).
- If extraction fails, reproduce `Rails.application.eager_load!` outside Woods first rather than
  suppressing an application boot error.

## 3. Connect MCP and verify

Wire the Index Server for the user's client(s) (Claude Code, Codex, Antigravity, Grok Build) via
`woods-mcp-config`, reconnect through the client, and verify `woods_status`, `search`, `lookup`,
and `dependents` on a known class (16 tools on Woods 2.2.0; 14 on 2.1.0).

## On-demand references

Load a reference file only when that path applies:
- **Upgrading an existing Woods install** (1.x → 2.x, 2.0 → 2.1, 2.1 → 2.2, or 1.6.4/2.0.1
  compatibility): read [references/upgrades.md](references/upgrades.md).
- **Automatic index maintenance, Puma/Foreman/Docker watchers, worktrees, or agent hooks:** read
  [references/maintenance-and-hooks.md](references/maintenance-and-hooks.md).
- **Optional lexical retrieval, embeddings (Ollama/OpenAI, pgvector/Qdrant), or Woods Map:** read
  [references/optional-backends.md](references/optional-backends.md).

## Handoff

Complete all requested setup steps and verify with real command and MCP output before concluding.
Report the installed Woods version/revision, branch, files changed, commands and results, index
path, verified MCP calls, retrieval status, automatic-maintenance owner (if configured), and any
remaining risks.

Canonical runbook: [AGENT_SETUP.md](https://github.com/lost-in-the/woods/blob/v2.2.0/docs/AGENT_SETUP.md).
