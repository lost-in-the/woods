# Security Policy

## Supported Versions

| Version | Supported | Until |
|---------|-----------|-------|
| 1.6.x | Security fixes only | 2027-02-20 |
| < 1.6 | No | n/a |

Only the newest patch of this maintenance line receives security fixes.
The current repository security policy on `main` defines support for newer lines.

## Reporting a Vulnerability

If you discover a security vulnerability in Woods, please report it responsibly.

**Do not open a public GitHub issue for security vulnerabilities.**

Instead, email **info@leah.wtf** with:

1. A description of the vulnerability
2. Steps to reproduce
3. The potential impact
4. Any suggested fix (optional)

## What to Expect

- **Acknowledgment** within 48 hours of your report
- **Assessment** within 1 week — we'll confirm whether it's a valid vulnerability and its severity
- **Fix timeline** depends on severity:
  - **Critical** (remote code execution, data exfiltration): Patch within 7 days
  - **High** (privilege escalation, injection): Patch within 14 days
  - **Medium/Low** (information disclosure, DoS): Patch in the next release

## Disclosure Timeline

- We follow a 90-day coordinated disclosure timeline
- We'll credit you in the release notes (unless you prefer to remain anonymous)
- We'll publish a security advisory on GitHub once the fix is released

## Security Considerations

Woods runs inside your Rails application and has access to:

- **Application source code** — extracted and written to the output directory as JSON
- **Database schema** — column names, types, indexes, and foreign keys (no row data)
- **Git metadata** — commit history, contributors, file change frequency
- **Runtime state** (Console MCP Server only) — live database queries within a rolled-back transaction

### Output Directory

Extracted data is written to `tmp/woods/` by default. This directory contains your application's source code and schema in structured JSON format. Treat it with the same sensitivity as your source code — do not expose it to untrusted parties.

### Console Server

The Console MCP Server provides live database access through a five-layer defense-in-depth stack (feature gate, blocked tables, credential scanner, column redaction, and SqlValidator + rolled-back transactions). Raw `console_sql` is disabled by default and requires an explicit opt-in via `config.console_sql_enabled = true` or `WOODS_CONSOLE_SQL_ENABLED=true` (alongside `console_embedded_read_tools = true` in embedded mode); raw SQL column redaction and text-based SQL policy checks are best-effort and not a sealed sandbox (prefer structured `console_query`, or upgrade to Woods 2.2+ where Console was removed). Despite these safeguards, the Console Server should only be used in development/staging environments, never in production. See [docs/CONSOLE_MCP_SETUP.md — Safety Model](docs/CONSOLE_MCP_SETUP.md#safety-model) for the full breakdown.

### MCP Transport

The MCP Index Server supports both stdio and HTTP transports. stdio is the default and has no network exposure. The HTTP transport (`exe/woods-mcp-http`) refuses to bind a non-loopback host unless `WOODS_MCP_HTTP_TOKEN` is set and validates incoming `Authorization: Bearer …` headers. It also enforces a default `Origin` allow-list via `OriginGuard` to mitigate DNS-rebinding attacks. TLS is not terminated in-process — front the HTTP transport with a reverse proxy (nginx, caddy) when exposing it beyond loopback. See [docs/MCP_HTTP_TRANSPORT.md](docs/MCP_HTTP_TRANSPORT.md) for the full deployment guide.

## Blast Radius

If extraction output leaks, what can an attacker do with it?

**What the output contains.** Application source code (inlined concerns, callback-resolved behavior), database schema (column names, types, indexes, foreign keys), route tables, migration history, gem versions, and git metadata (commit history, contributor emails, file change frequency).

**What the output does not contain.** No row-level data from your database — Woods extracts schema only. No environment variables, no `Rails.application.credentials`, no API keys, no session state, no request logs, no customer data.

| Leak scenario | Attacker gains | Attacker does not gain |
|---|---|---|
| `tmp/woods/` directory exfiltrated | Source code + schema equivalent to a git clone + `rails db:schema:dump` | Database rows, secrets, tokens, customer data |
| MCP Index Server token leaked (HTTP transport) | Read-only query access to the extracted index — no write or execution paths | Shell access, database row data, secrets |
| Notion sync database compromised | Model and column summaries synced to Notion | Anything not mirrored — source code stays local |
| Console MCP Server exposed (dev/staging) | Read-only database access through a rolled-back transaction, bounded by TableGate + Redactor + SqlValidator | Write access (rolled back), full credentials (redacted), blocked tables |

**Mitigation.** Treat `tmp/woods/` as source-equivalent — keep it out of world-readable directories and public container images. Rotate `WOODS_MCP_HTTP_TOKEN` on compromise. Keep `console_mcp_enabled = false` in production regardless of environment, since the console layers are defense-in-depth and not primary controls.


### Unreleased Console maintenance protections

Console reads use an independent rollback boundary on their leased connection. Woods-owned diagnostics are bounded and credential-scanned; host/database logging requires separate protection. Credential refresh retains the current and immediately preceding sets, advancing only on changed snapshots; restart resets that window. Response byte limits bound emitted results, not driver allocation or application serializers. See [the Console guide](docs/CONSOLE_MCP_SETUP.md#unreleased-maintenance-controls).
