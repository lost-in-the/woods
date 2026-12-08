---
name: woods-agent-enable
description: >-
  Wire a repository's shared coding-agent setup to use Woods by default — project MCP config,
  index-first instructions in CLAUDE.md/AGENTS.md/GEMINI.md/GROK.md, and optional project skills.
  Use when onboarding a team or repo to Woods; skip if Woods is already wired into the repo.
---

# Enable Woods for a repository's agents

Installing the gem gives one developer an index; wiring the repository gives every future agent
session across Claude Code, Codex, Antigravity, and Grok Build index-first access. Because these
edits touch shared checked-in files, propose the diff and obtain approval before writing, match
existing repo conventions, and preserve unrelated content.

## Preflight

Run these read-only checks directly without asking approval to confirm Woods works before
advertising it to every session:

```bash
bundle info woods
bin/rails woods:validate
bin/rails woods:stats
```

If the gem or index is missing, complete `woods-setup` first. Record:
- installed Woods version,
- host vs. Docker Compose execution and index path,
- which coding-agent clients the team uses (Claude Code, Codex, Antigravity, Grok Build, or
  multiple).

## 1. Project MCP configuration

Wire the **Index Server only** using the shape that matches the team's clients and host/Docker
runtime (see `woods-mcp-config` and [references/client-wiring.md](references/client-wiring.md)).

- Never configure a Console entry: the Console MCP server was removed in Woods 2.2.0.
- For Claude Code on Woods `>= 2.0.0.beta3`, check `bundle exec woods-agent-config --help` and
  prefer its reviewed plan/apply workflow (`woods-agent-config setup --client claude --scope project`)
  over hand-editing; keep `.woods-agent-config.json` out of Git and never overwrite edited managed
  sections or remove active locks.

## 2. Index-first repo instructions

Add or extend a concise section in the repository's standing instruction file (`AGENTS.md` is read
by Codex, Antigravity, and Grok Build; `CLAUDE.md` is read by Claude Code and Grok Build; keep
one canonical source or link them to avoid drift). Keep it to the contract — the connected
server's `tools/list` is the tool manual:

```markdown
## Codebase index (Woods)

A Woods MCP server ("woods") serves a runtime-accurate index of this Rails app.
Call `woods_status` first; for structural questions prefer `search` → `lookup` →
`dependencies`/`dependents`/`trace_flow` (plus `path` when in `tools/list`) over broad file
reading or grep. "Not found" or zero static dependents is evidence about the index, not runtime
absence — check generation freshness and `metadata.dynamic_dispatch` before concluding. Refresh
after edits with `bin/rails woods:incremental` (or run `woods:watch`). If Woods Map is mounted
(e.g. `/woods`), include clickable `/woods/units/...`, `/woods/impact?focus=...`, or
`/woods/trail?entry=...&gen=N` links alongside the served generation number when handing findings
to humans.
```

Adapt commands for Docker prefixes, custom index paths, or repo task aliases.

## 3. Optional project skill

Read [references/client-wiring.md](references/client-wiring.md) for per-client MCP/instruction
paths and how to add a lightweight repository skill (`.agents/skills/<app>-codebase/SKILL.md`
or `.claude/skills/<app>-codebase/SKILL.md`) seeded from real `domain_clusters` and `pagerank`
output when the team wants stronger domain triggering.

## Handoff

Complete every approved change and verify end-to-end before concluding. Report the files changed,
the MCP entries added, which client instruction files were updated, and
one verified end-to-end `woods_status` call through a configured client (not a raw JSON-RPC probe).
Remind the owner that sessions pick up config changes on next start and that index accuracy
depends on keeping extraction current.

Canonical guides: [AGENT_SETUP.md](https://github.com/lost-in-the/woods/blob/v2.2.0/docs/AGENT_SETUP.md),
[AGENT_GUIDE.md](https://github.com/lost-in-the/woods/blob/v2.2.0/docs/AGENT_GUIDE.md).
