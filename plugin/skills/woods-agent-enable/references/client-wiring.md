# Repository Wiring by Agent Client

Load this file when choosing checked-in config, instruction, and skill locations for a team's
coding agents.

## Client file map

| Client | Project MCP config | Repo instructions | Repo skills (on-demand) |
|---|---|---|---|
| **Claude Code** | `.mcp.json` (managed via `woods-agent-config` or generator) | `CLAUDE.md` (or `.claude/rules/*.md`) | `.claude/skills/<name>/SKILL.md` |
| **Codex** | `.codex/config.toml` (`[mcp_servers.woods]`) | `AGENTS.md` (32 KiB default budget) | `.agents/skills/<name>/SKILL.md` |
| **Antigravity** | `.agents/mcp_config.json` (global `~/.gemini/config/mcp_config.json`, or plugin `mcp_config.json`) | `AGENTS.md` or `GEMINI.md` (24 KB/file cap) | `.agents/skills/<name>/SKILL.md` |
| **Grok Build** | `.grok/config.toml` (`[mcp_servers.woods]`) or `.mcp.json` | `AGENTS.md`, `GROK.md`, or `CLAUDE.md` | `.grok/skills/`, `.agents/skills/`, or `.claude/skills/` |

## Avoiding instruction duplication across clients

- Keep the canonical Woods section in `AGENTS.md` (loaded natively by Codex, Antigravity, and Grok
  Build).
- If the repository also uses Claude Code (`CLAUDE.md`), either add the same short 10-line block
  there or reference `AGENTS.md` per the repository's existing convention — do not paste full tool
  schemas or setup runbooks into always-loaded instruction files.
- Keep `CLAUDE.md` under ~200 lines and `AGENTS.md` well under 24 KB so rules are never truncated
  or demoted.

## Managed Claude Code configuration (`woods-agent-config`)

On Woods `>= 2.0.0.beta3`, check `bundle exec woods-agent-config --help` before manual edits:
- Use `setup`, `update`, or `remove` with explicit `--client claude --scope project --root "$PWD" --plan FILE`,
  review the plan, then run `apply FILE`.
- Keep `.woods-agent-config.json` out of Git; never infer ownership from a server name, overwrite
  user-edited managed sections, or remove active lock files.
- Plans and recovery journals hold private config bytes; use a private non-symlink temp directory.
- Runbook: [managed configuration](https://github.com/lost-in-the/woods/blob/v2.2.0/docs/AGENT_SETUP.md#managed-claude-code-configuration).

## Optional repository-level skill

When the team wants stronger domain triggering than standing instructions provide:
1. Place `SKILL.md` under `.agents/skills/<app>-codebase/SKILL.md` (discovered by Codex,
   Antigravity, and Grok Build) and/or `.claude/skills/<app>-codebase/SKILL.md` (Claude Code).
2. Keep YAML frontmatter strictly portable (`name` + third-person `description` naming the app and
   its core domains).
3. Seed entry-point identifiers, domain cluster names, and high-impact hubs from real
   `domain_clusters` and `pagerank` output rather than inventing them, and state that the live
   Woods index — not the skill text — is the source of truth as the app evolves.
