# Woods MCP Client Configurations

Read only the section for the client you are configuring.

## 1. Claude Code (`.mcp.json`)

Prefer managed setup on Woods `>= 2.0.0.beta3` (check `bundle exec woods-agent-config --help`):

```bash
bundle exec woods-agent-config setup --client claude --scope project --root "$PWD" --plan /private/tmp/woods-plan.json
bundle exec woods-agent-config apply /private/tmp/woods-plan.json
```

Keep `.woods-agent-config.json` out of Git, use a real non-symlink temp directory for plans, and
never delete a receipt to bypass a conflict (see
[managed configuration](https://github.com/lost-in-the/woods/blob/v2.2.0/docs/AGENT_SETUP.md#managed-claude-code-configuration)).
Alternatively, `bin/rails generate woods:install --mcp-config --skip` writes the same path-free
entry without replacing an existing `woods` server:

```json
{
  "mcpServers": {
    "woods": {
      "type": "stdio",
      "command": "sh",
      "args": [
        "-c",
        "if [ -n \"$CLAUDE_PROJECT_DIR\" ]; then cd \"$CLAUDE_PROJECT_DIR\" || exit 1; fi; exec bundle exec woods-mcp-start --checkout --await-index"
      ]
    }
  }
}
```

Keep `$CLAUDE_PROJECT_DIR` (not `${CLAUDE_PROJECT_DIR}`) so the shell expands it from the server's
environment.

## 2. Codex (`.codex/config.toml` or `~/.codex/config.toml`)

Register in trusted project `.codex/config.toml` (or user `~/.codex/config.toml` with explicit
`cwd`):

```toml
[mcp_servers.woods]
command = "bundle"
args = ["exec", "woods-mcp-start", "--checkout", "--await-index"]
```

Add `env = { WOODS_RETRIEVAL_MODE = "lexical" }` if enabling provider-free lexical retrieval.

## 3. Antigravity (`.agents/mcp_config.json` or `~/.gemini/config/mcp_config.json`)

Register in project `.agents/mcp_config.json`, global `~/.gemini/config/mcp_config.json`, or a
plugin's `mcp_config.json`:

```json
{
  "mcpServers": {
    "woods": {
      "command": "bundle",
      "args": ["exec", "woods-mcp-start", "--checkout", "--await-index"]
    }
  }
}
```

Antigravity supports **stdio** and **Streamable HTTP** (`"url"`). Legacy HTTP+SSE (`2024-11-05`)
is unsupported.

## 4. Grok Build (`.grok/config.toml`, CLI, or `.mcp.json`)

Grok Build CLI/Desktop supports local stdio MCP servers directly:

```bash
grok mcp add woods -- bundle exec woods-mcp-start --checkout --await-index
grok mcp doctor woods
```

Or in `.grok/config.toml` / `~/.grok/config.toml` (Grok Build also reads project `.mcp.json`):

```toml
[mcp_servers.woods]
command = "bundle"
args = ["exec", "woods-mcp-start", "--checkout", "--await-index"]
```

**xAI Public API note:** The raw xAI Remote MCP API (`type: "mcp"`) supports remote HTTP/SSE only
and cannot launch local `stdio` commands directly; use Grok Build or an authenticated HTTP bridge.

## 5. Pre-2.2.0 or generic stdio clients (machine-local — do not commit)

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
