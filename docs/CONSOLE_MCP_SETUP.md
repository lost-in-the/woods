# Console MCP Server Setup

The Console MCP Server gives AI tools (Claude Code, Cursor, Windsurf) live access to your Rails application: real database counts, record lookups, schema inspection, and job monitoring — all inside rolled-back transactions.

## Transport Options at a Glance

| Option | How it works | When to use |
|--------|-------------|-------------|
| [Stdio via rake](#option-a-stdio-via-rake-recommended) | Rake task boots Rails, runs MCP in-process | Local dev, simplest setup |
| [Docker](#option-b-docker) | Same rake task, piped through `docker exec -i` | Docker/Compose environments |
| [HTTP/Rack middleware](#option-c-http-rack-middleware) | Middleware mounts `/mcp/console` endpoint | Shared access, multiple clients |
| [SSH remote bridge](#option-d-ssh-remote-bridge) | Separate bridge process over stdio | Remote servers, production-adjacent |

---

## Option A: Stdio via Rake (Recommended)

The simplest setup. The `woods:console` rake task boots Rails, then starts the embedded MCP server using stdio transport. All queries run in-process via ActiveRecord — no separate bridge process needed.

### Prerequisites

1. `gem 'woods'` in your Gemfile
2. `bundle install`

### How It Works

The rake task does two things before starting the MCP server:

1. **Captures stdout before Rails boots.** Rails boot emits OpenTelemetry warnings, gem notices, and other output to stdout. An MCP client cannot parse these as JSON-RPC — they break the protocol. The rake task redirects stdout → stderr immediately, saves the real stdout fd, and restores it after boot completes.
2. **Calls `Rails.application.eager_load!`** to load all application models. Without eager loading, only the models that happen to be autoloaded before the first query appear in the registry.

### MCP Client Configuration

**Claude Code** (`.mcp.json` or `claude_desktop_config.json`):

```json
{
  "mcpServers": {
    "rails-console": {
      "command": "bundle",
      "args": ["exec", "rake", "woods:console"],
      "cwd": "/path/to/your/rails-app"
    }
  }
}
```

**Cursor / Windsurf** (`.cursor/mcp.json`):

```json
{
  "mcpServers": {
    "rails-console": {
      "command": "bundle",
      "args": ["exec", "rake", "woods:console"],
      "cwd": "/path/to/your/rails-app"
    }
  }
}
```

### What Happens Under the Hood

```
MCP client (Claude Code)
  │
  │ spawns via stdio
  │
  ▼
rake woods:console
  │
  ├─ capture $stdout before boot
  ├─ Rake::Task[:environment].invoke  (Rails boots)
  ├─ load exe/codebase-console
  │    ├─ Rails.application.eager_load!
  │    ├─ build model registry from ActiveRecord::Base.descendants
  │    ├─ Server.build_embedded(model_validator:, safe_context:, ...)
  │    └─ MCP::Server::Transports::StdioTransport.new(server).open
  │
  └─ MCP server responds to tool calls via stdin/stdout
```

---

## Option B: Docker

Same embedded approach as Option A, but piped through `docker exec -i`. The `-i` flag keeps stdin open for the MCP protocol. The container must be running before the MCP client starts.

### Prerequisites

- Running container with Rails app
- `woods` gem in the container's Gemfile

### MCP Client Configuration

**Claude Code:**

```json
{
  "mcpServers": {
    "rails-console": {
      "command": "docker",
      "args": [
        "exec", "-i",
        "your_app_web_1",
        "bundle", "exec", "rake", "woods:console"
      ]
    }
  }
}
```

**Docker Compose** (when the service name is `web`):

```json
{
  "mcpServers": {
    "rails-console": {
      "command": "docker",
      "args": [
        "exec", "-i",
        "myapp-web-1",
        "bundle", "exec", "rake", "woods:console"
      ]
    }
  }
}
```

> **Note:** The container name in MCP config must match exactly what `docker ps` shows. Docker Compose generates names like `<project>-<service>-<index>`. Check with `docker ps --format '{{.Names}}'`.

### Environment Variables

If your Rails app requires environment variables at boot (credentials, database URL), pass them via `docker exec -e` or ensure they are set in the container already:

```json
{
  "mcpServers": {
    "rails-console": {
      "command": "docker",
      "args": [
        "exec", "-i",
        "-e", "RAILS_ENV=development",
        "your_app_web_1",
        "bundle", "exec", "rake", "woods:console"
      ]
    }
  }
}
```

---

## Option C: HTTP/Rack Middleware

Mount the console as a Rack middleware endpoint. The MCP client connects over HTTP using the streamable-http transport instead of spawning a subprocess. Useful when multiple clients need shared access, or when stdio subprocess spawning is not practical.

### Prerequisites

1. `gem 'woods'` in Gemfile
2. `bundle install`
3. A running Rails server accessible to the MCP client

### Rails Configuration

In an initializer (`config/initializers/woods.rb`):

```ruby
Woods.configure do |config|
  config.console_mcp_enabled = true
  config.console_mcp_path = '/mcp/console'       # default
  config.console_redacted_columns = %w[password_digest api_key ssn]
end
```

The middleware registers itself automatically via the gem's Railtie when `console_mcp_enabled` is true. To mount it manually:

```ruby
# config/application.rb
config.middleware.use Woods::Console::RackMiddleware, path: '/mcp/console'
```

The existing `console_mcp_allowed_origins` setting is applied to both Woods'
Origin guard and the SDK transport guard; allowed hostnames are derived from
these explicit origins. Loopback remains the default. For a remote endpoint,
include its public origin and each browser origin, with the actual port when
cross-origin (for example `https://console.example.com` and
`https://dashboard.example.com:8443`). Keep the configured Console bearer token;
allowlisting an origin does not authenticate a request. See
[HTTP origin and Host checks](MCP_HTTP_TRANSPORT.md#browser-origins-dns-rebinding-defense).

**Unreleased maintenance correction after 1.6.3:** every enabled middleware
mount checks the current bearer token and allowed origins before constructing
its transport. This includes manual mounts earlier in the Rails middleware
stack. A missing or short token refuses HTTP access; disabled mounts retain
their existing 410 response. A manually constructed middleware validates its
origin configuration immediately, even when Console is disabled; invalid entries
prevent construction. Check the loaded revision when validating a Git checkout,
since its version can still name the previous release.

The 1.6.4 Railtie scopes authentication and origin guards to the
`console_mcp_path` prefix. Other application paths pass through unchanged. If
application-wide access control is required, configure it separately; Console
configuration no longer applies these guards to every application request.

### MCP Client Configuration

**Claude Code** (streamable-http transport):

```json
{
  "mcpServers": {
    "rails-console": {
      "type": "streamable-http",
      "url": "http://localhost:3000/mcp/console"
    }
  }
}
```

For production or staging, use HTTPS and restrict the path with authentication middleware upstream.

### What Happens Under the Hood

The middleware lazy-initializes the MCP server on first request:

```
First HTTP request to /mcp/console
  │
  ├─ mutex-locked initialization
  │    ├─ Rails.application.eager_load!
  │    ├─ build model registry from ActiveRecord::Base.descendants
  │    └─ Server.build_embedded(...)
  │         └─ StreamableHTTPTransport wraps the server
  │
  └─ subsequent requests: transport.handle_request(rack_request)
```

Each request gets its own database connection from the connection pool. `SafeContext` wraps that connection in a rolled-back transaction.

### Security Note

The HTTP endpoint grants read access to live database data. In production environments:

- Restrict the path to internal networks or authenticated users
- Use `console_redacted_columns` to redact sensitive fields (see [Configuration Options](#configuration-options))
- Consider mounting only in `development` and `staging` environments

---

## Option D: SSH Remote Bridge

The original bridge architecture for cases where the MCP client cannot spawn a subprocess directly into the Rails environment (remote servers, production-adjacent access, air-gapped apps). The `woods-console-mcp` binary runs on the client side and connects to a bridge process inside the Rails environment.

### How It Works

```
MCP client
  │
  ├─ spawns: woods-console-mcp (reads console.yml)
  │
  ▼
ConnectionManager (on client)
  │
  │ JSON-lines over stdio (ssh or docker exec)
  │
  ▼
Bridge process (inside Rails environment)
  │
  └─ evaluates queries in Rails console
```

### Configuration

Create `~/.woods/console.yml` (or point `CODEBASE_CONSOLE_CONFIG` to any YAML file):

```yaml
# Direct process (same machine, different process)
connection:
  mode: direct

# Docker
connection:
  mode: docker
  service: web
  compose_file: docker-compose.yml

# SSH
connection:
  mode: ssh
  host: app.example.com
  user: deploy
  command: cd /app && bundle exec rails runner -
```

Override config path with environment variable:

```bash
CODEBASE_CONSOLE_CONFIG=/path/to/console.yml woods-console-mcp
```

### MCP Client Configuration

```json
{
  "mcpServers": {
    "rails-console": {
      "command": "woods-console-mcp",
      "env": {
        "CODEBASE_CONSOLE_CONFIG": "/path/to/console.yml"
      }
    }
  }
}
```

> **Tier support:** The bridge architecture supports all 31 tools across all 4 tiers. The embedded approach (Options A–C) supports only Tier 1 tools — see [Tool Support by Mode](#tool-support-by-mode).

---

## Tool Support by Mode

All 31 tools are registered and visible in the MCP server regardless of transport. However, **Tier 2–4 tools return an "unsupported in embedded mode" error** when called via Options A–C (embedded executor). Only the bridge architecture (Option D) supports those tiers.

### Tier 1: Read-Only (9 tools) — Supported in all modes

| Tool | Description |
|------|-------------|
| `console_status` | Health check: available models and database adapter |
| `console_schema` | Column types, nullability, defaults; optionally includes indexes |
| `console_count` | Record count matching scope conditions |
| `console_sample` | Random sample of records (max 25) |
| `console_find` | Find a record by primary key or unique column |
| `console_pluck` | Extract column values with optional distinct (max 1000 rows) |
| `console_aggregate` | Run `sum`, `average`, `minimum`, `maximum`, or `count` on a column (column optional for `count`) |
| `console_association_count` | Count associated records for a specific record |
| `console_recent` | Recently created/updated records (max 50) |

### Tier 2: Domain-Aware (9 tools) — Bridge only

| Tool | Description |
|------|-------------|
| `console_diagnose_model` | Full model diagnostic: counts, recent records, aggregates |
| `console_data_snapshot` | Record with associations for debugging (depth 1–3) |
| `console_validate_record` | Run validations on an existing record with optional changes |
| `console_validate_with` | Validate attributes against a model without persisting |
| `console_check_setting` | Check a configuration setting value |
| `console_update_setting` | Update a setting (requires confirmation) |
| `console_check_policy` | Check authorization policy for a record and user |
| `console_check_eligibility` | Check feature eligibility for a record |
| `console_decorate` | Invoke a decorator and return computed attributes |

### Tier 3: Analytics (10 tools) — Bridge only

| Tool | Description |
|------|-------------|
| `console_slow_endpoints` | Slowest endpoints by response time |
| `console_error_rates` | Error rates by controller or overall |
| `console_throughput` | Request throughput over time |
| `console_job_queues` | Job queue statistics |
| `console_job_failures` | Recent job failures |
| `console_job_find` | Find a job by ID, optionally retry (requires confirmation) |
| `console_job_schedule` | Scheduled/upcoming jobs |
| `console_redis_info` | Redis server information by section |
| `console_cache_stats` | Cache store statistics |
| `console_channel_status` | ActionCable channel status |

### Tier 4: Guarded (3 tools) — Bridge only

| Tool | Description |
|------|-------------|
| `console_eval` | Execute arbitrary Ruby code (requires confirmation, 10s timeout) |
| `console_sql` | Execute read-only SQL — `SELECT` and `WITH...SELECT` only |
| `console_query` | Enhanced query builder with joins, grouping, and HAVING |

---

## Configuration Options

Set these in your Rails initializer:

```ruby
Woods.configure do |config|
  # Master on/off switch for the Console MCP feature (Layer 0). Default: false.
  # Applies to every transport: stdio (rake / rails runner), bridge, and Rack.
  # When false, entry points exit with a "disabled" notice (stdio) or return
  # 410 Gone (Rack). Set to true only after configuring the layers below that
  # match your threat model.
  config.console_mcp_enabled = true

  # URL path for the Rack middleware endpoint. Default: '/mcp/console'.
  config.console_mcp_path = '/mcp/console'

  # Layer 1 — Table names that must never appear in a response. Default: [].
  # Matched against :model (resolved via ActiveRecord), :table, and :sql args.
  # A blocked table rejects the tool call at dispatch — before the executor runs.
  # Case-insensitive.
  config.console_blocked_tables = %w[authorizations credentials]

  # Layer 2 — Content-shape credential scanner. Walks the final response tree
  # and replaces credential-shaped substrings (Stripe sk_*, AWS AKIA*, GCP
  # private keys, GitHub ghp_*, generic high-entropy tokens) with "[REDACTED]".
  # Runs regardless of column naming, so it catches leaks that column-based
  # redaction alone would miss. Default: [] (every pattern active).
  #
  # Accepts a list of pattern symbols to skip. Useful when a rule produces
  # false positives in your data. Pass the :all sentinel to disable the
  # scanner entirely (no layer-2 processing runs).
  config.console_disabled_scanner_patterns = %i[stripe_publishable_key]
  # config.console_disabled_scanner_patterns = %i[all]  # disable scanner entirely

  # Layer 2 augmentations — parse-time eval guard + boot-time credential index.
  # Default: true. When true:
  #   - Woods::Console::EvalGuard refuses console_eval payloads that reach
  #     Rails.application.credentials, ENV, reflection escapes, or credential-
  #     file reads at parse time (before the bridge sees the snippet).
  #   - Woods::Console::CredentialIndex walks Rails.application.credentials.config
  #     once at server boot and substring-redacts those values from every MCP
  #     response — so credentials whose shape no scanner pattern recognizes
  #     (Twilio auth tokens, hand-rolled HMAC seeds, third-party webhook
  #     signing keys) are still caught when their exact contents appear.
  # See "console_credential_defense_enabled" section below for scope and
  # multi-DB caveats.
  config.console_credential_defense_enabled = true

  # Layer 3 — Column names to redact from all query results. Default: [].
  # Replaced with "[REDACTED]" in output.
  config.console_redacted_columns = %w[password_digest encrypted_password api_key ssn token]

  # Layer 3 — EAV (key-value) redaction patterns. Default: [].
  # See `console_redacted_key_values` section below for the pattern contract.
  config.console_redacted_key_values = [
    { key_column: 'key', value_column: 'value',
      sensitive_keys: %w[stripe_access_token oauth_token] }
  ]

  # Unlock console_sql / console_query in the embedded executor. Default: false.
  # Flows through to the Rack middleware AND the stdio entry point (rake / rails runner).
  # See "Unlocking console_sql / console_query in embedded mode" below.
  config.console_embedded_read_tools = false
end
```

### `console_mcp_enabled` (Layer 0 — feature gate)

Until this flag is `true`, none of the transports route traffic:

- `exe/woods-console-mcp` (bridge stdio) and `exe/woods-console` (embedded stdio) print a notice to stderr and exit 1. MCP clients see the process fail to start.
- `Woods::Console::RackMiddleware` returns `410 Gone` with a JSON body pointing here. Non-matching paths pass through untouched.

Keep the flag off in environments where the Console isn't needed (production web tier, CI). Flip it on per-environment — e.g. in `config/environments/development.rb` or a staging-only initializer — once the layers below are configured for that environment's threat model.

### `console_blocked_tables` (Layer 1 — table gate)

The unreleased maintenance security patch checks the resolved SQL relation before
model-tool reads, including default scopes and association reads. A model's nominal
table being allowed does not authorize a scope that reads a blocked table.
SQLite SQL uses a conservative table-reference grammar: use simple bare,
double-quoted, or backtick identifiers and SELECT subqueries. Unsupported table
factors are refused before execution. This maintenance line retains its existing
dangerous-function denylist; it does not adopt the v2 function allowlist. Quoted
spellings of already denied function names are denied too.


Entries are lowercased table names. A tool call is rejected at dispatch time when:

- `:model` argument resolves to a model whose `table_name` is blocked
- `:table` argument names a blocked table
- `:sql` argument references a blocked table (matched on identifier tokens, case-insensitive)

Use this to wall off tables that shouldn't appear in agent context regardless of redaction posture — EAV credential stores (`authorizations`, `settings` with secrets), audit logs with full request bodies, or PII stores with legal access restrictions. Rejection is observable via the `console.table_gate.rejected` structured log line.

### `console_disabled_scanner_patterns` (Layer 2 — content scanner)

The unreleased maintenance patch redacts protected fields before custom JSON serializers run, materializes the response, and redacts again before credential scanning. This covers Symbol values and fields introduced during serialization. Both response renderers consume this same checked representation.

The scanner runs after Layer 3 redaction, so it catches credential shapes that column and EAV patterns miss — e.g. a Stripe key pasted into a free-text `note` field, a JWT returned from a custom SQL query, or an access token logged by a callback. See `lib/woods/console/credential_scanner.rb` for the full rule list.

Scanner hits emit a `console.credential_scan.hits` warn-level structured log line with per-pattern counts, so you can audit how often the net fires in practice. Prefer fixing the upstream cause (moving the secret out of the leaking column) over disabling a rule — per-pattern opt-outs are an escape hatch, not a primary knob.

Setting `console_disabled_scanner_patterns = %i[all]` disables the entire scanner. No layer-2 processing runs — Layer 3 (column + EAV redaction) and Layer 4 (SqlValidator + SafeContext) continue to fire. Use this only when the pattern scanner interferes with a legitimate workflow and the remaining layers cover the threat model; prefer a per-pattern opt-out otherwise.

### `console_credential_defense_enabled` (parse-time eval guard + boot-time credential index)

Two complementary defenses share this flag, both gating credential exfiltration that the shape-pattern scanner cannot catch on its own:

- **Parse-time eval guard.** `Woods::Console::EvalGuard` walks the normalized AST of every `console_eval` payload and raises before the bridge ever sees it when the snippet reaches `Rails.application.credentials.*`, `Rails.application.secrets.*`, `ENV` (any form), reflection escapes (`eval`, `instance_eval`, `send`, `const_get`, `binding`, etc.), or credential-file reads (`File.read('config/master.key')`, `File.read('config/credentials.yml.enc')`, etc.). Refusal yields a clean MCP error response (`error: true`) — no transport-level exception, no partial output. Unparseable payloads are also refused, since a snippet that won't parse can't be reasoned about.

  **Reachability (v0.2).** EvalGuard is the first of five controls on the embedded `console_eval` opt-in — see [`console_eval` opt-in (`WOODS_CONSOLE_UNSAFE_EVAL`)](#console_eval-opt-in-woods_console_unsafe_eval) below. On hosts that haven't opted in, `console_eval` still short-circuits with the `eval_disabled` refusal and this guard is not reached. Bridge-process mode (in development) will call the same guard before shipping the payload to the remote worker.

- **Boot-time credential index.** `Woods::Console::CredentialIndex` walks `Rails.application.credentials.config` once at server boot, collects every string leaf with length ≥ 12, and substring-redacts those values from every MCP response. This catches credentials whose *shape* the scanner doesn't recognize but whose *exact contents* Rails already knows — Twilio auth tokens, hand-rolled HMAC seeds, third-party webhook signing keys, custom OAuth client secrets. Hits are marked `[REDACTED:credential]` (distinct from the scanner's `[REDACTED]`) and counted under a `:credential_index` key so audit output shows which layer caught the leak.

**Restart required after credential rotation.** The index is built once at process start and held in memory for the lifetime of the MCP process. When a host app rotates Rails credentials (`rails credentials:edit`), the MCP process keeps the pre-rotation secrets in its Set until the process is restarted — new secrets are not picked up automatically. Only the Layer 2 shape-pattern scanner (Stripe `sk_*`, AWS `AKIA*`, etc.) can catch newly-rotated values before restart.

**Rebuild hook for rotation jobs.** If you rotate credentials from a Rake task or a deployment hook and want to avoid a full restart, call:

```ruby
Woods::Console::Server.rebuild_credential_index(rails_app: Rails.application)
```

This reads a fresh encrypted-file and key snapshot, without changing Rails' cached application credentials, and replaces the index in every live embedded Console server in this process. Each response scan keeps one complete index; a rotation cannot change its index halfway through a response. Servers released by their transports are not retained by this registry. A later server construction also reads fresh credentials.

A refresh failure (including missing files or keys, failed decryption, and invalid YAML) raises and leaves every existing index intact. Treat a failed rebuild as an operational failure: resolve the credentials deployment and retry, or restart after verification. A valid empty credential mapping retains the immediately preceding set for one changed rotation. A successful changed rebuild retains the current and immediately preceding credential sets; unchanged and failed rebuilds do not advance that window. Restarting begins with only the current set. Custom `rails_app:` collaborators that expose `credentials.config` remain supported; those collaborators own freshness of their returned config.

The method is a no-op (returns `nil`) when no live scanner remains or when `console_credential_defense_enabled` is `false`. Normal server boot still permits unavailable credentials and falls back to the other configured defenses; this permissive boot behavior does not apply to an explicit rebuild.

**Rotation warning.** At boot time, Woods checks whether any credentials file (`config/credentials.yml.enc`, `config/credentials/<env>.yml.enc`) was modified *after* the process started. When it detects this, it emits a `console.credential_index.stale` warn-level structured log line with the file path, mtime, and a hint to restart or call `rebuild_credential_index`. This check is on by default; disable it with:

```ruby
config.console_credential_rotation_warning = false
```

**Multi-DB / sharded caveat.** The index reflects only the credentials available to the *Rails process* that boots the Console MCP server. A separate database that holds its own secrets (e.g., a vendored CMS app sharing the same Rails host) is not in scope — for those, lean on Layer 3 (`console_redacted_columns` / `console_redacted_key_values`) and Layer 1 (`console_blocked_tables`).

**Missing master key.** In environments without `config/master.key` (CI, fresh checkouts), the index build catches `MissingKeyError` / `InvalidMessage` by class name and returns an empty index — the server still boots and the parse-time eval guard plus every other defense layer remain in effect.

Set the flag to `false` only if a legitimate workflow requires reading credentials through `console_eval`. The bridge-side enforcement (`SafeContext`, `SqlValidator`, blocked tables) remains in place either way.

### `console_redacted_columns`

Redaction replaces matching column values with `"[REDACTED]"` before the MCP response is sent. Column names are matched by string, case-sensitive — use the exact names from your database schema.

**Ships with a curated credential default list** (`Woods::DEFAULT_CONSOLE_REDACTED_COLUMNS`, ~30 columns) covering Devise, Doorkeeper, Rodauth, has_secure_password, devise-two-factor, and common hand-rolled auth shapes: `password`, `password_digest`, `encrypted_password`, `crypted_password`, `salt`, `otp_secret`, `encrypted_otp_secret`, `two_factor_secret`, `backup_codes`, `reset_password_token`, `confirmation_token`, `unlock_token`, `remember_token`, `invitation_token`, `access_token`, `refresh_token`, `auth_token`, `api_token`, `api_key`, `bearer_token`, `client_secret`, `webhook_secret`, `signing_secret`, `session_secret`, `private_key`, `encrypted_private_key`, `key_hash`, `token`, `secret`.

Extend or override rather than reassigning blindly:

```ruby
# Extend — keep all defaults plus app-specific columns
config.console_redacted_columns = Woods::DEFAULT_CONSOLE_REDACTED_COLUMNS + %w[cart_token share_token]

# Add PII on top of the credential defaults
config.console_redacted_columns = Woods::DEFAULT_CONSOLE_REDACTED_COLUMNS + %w[email phone_number ssn]

# Remove a default that over-redacts in your app (e.g., `token` is a non-secret slug)
config.console_redacted_columns = Woods::DEFAULT_CONSOLE_REDACTED_COLUMNS - %w[token]

# Replace entirely — only do this if you've audited the default list against your schema
config.console_redacted_columns = %w[password_digest api_key]
```

Columns intentionally **excluded** from the default list because they cause over-redaction in apps that use them legitimately:

- `key` — ActiveStorage blob keys, EAV key columns, translation keys
- `name` — universal non-secret identifier
- PII columns (`ssn`, `tax_id`, `dob`) — org-specific compliance concern, prefer explicit opt-in

Redaction is shape-aware and covers every tool that returns row data:

| Tool                                  | Output shape                                              | How redaction applies |
| ------------------------------------- | --------------------------------------------------------- | --------------------- |
| `console_find`                        | `{record: Hash}`                                          | Redacted column keys are replaced inside the nested record |
| `console_sample`, `console_recent`    | `{records: [Hash, ...]}`                                  | Each record hash is redacted |
| `console_sql`, `console_query`        | `{columns: [...], rows: [[...], ...], count: N}`          | Positional — rows are redacted by matching the `columns` header |
| `console_pluck`                       | `{columns: [...], values: [[...], ...]}` or `{values: [...]}` for a single column | Positional — multi-column rows and flat single-column arrays both covered |
| `console_count`, `console_aggregate`, `console_association_count`, `console_schema` | No row data | Nothing to redact |

Redaction is defense-in-depth — prefer not storing plaintext secrets in database columns in the first place — but it keeps configured credential columns out of the agent's transcript when `console_sample`, `console_find`, or the Tier 4 read tools return matching rows.

### `console_redacted_key_values`

See [read policy compatibility](#read-policy-compatibility) for SQL column-list
restrictions, conservative typed masking, exact key spelling and binary columns.

**Unreleased maintenance correction after 1.6.3:** SQL and structured selections
must preserve protected column identity. Aliases, aggregates, EAV values without
the matching key from the same source, and ambiguous multi-source EAV reads can
be refused. Selecting explicit, unaliased scalar columns is the recovery path.
PostgreSQL whole-row projections and unknown result types refuse while redaction
is configured. Protected single-column arrays and hashes are masked as complete
cells; overlapping credential matches are masked before response rewriting.
Legacy tool availability and SQL function policy remain unchanged.

Column-name redaction falls short when credentials are stored in a **key-value (EAV)** table — e.g. a Stripe Connect `authorizations` row of `{key: "stripe_access_token", value: "sk_live_..."}`. The column holding the secret is called `value`, which is generic: adding `value` to `console_redacted_columns` would over-redact every unrelated row in the table.

`console_redacted_key_values` takes one or more patterns that describe "when a row has `key_column` set to one of these names, redact its `value_column`":

```ruby
# Example: an `authorizations` table — pattern works on both MySQL and PostgreSQL.
config.console_redacted_key_values = [
  {
    key_column:     'key',
    value_column:   'value',
    sensitive_keys: %w[stripe_access_token stripe_publishable_key stripe_user_id
                       oauth_token refresh_token client_secret]
  }
]
```

```ruby
# An app with a generic `settings` table on MySQL or PostgreSQL uses a different
# column layout — patterns stack without interfering.
config.console_redacted_key_values = [
  { key_column: 'name', value_column: 'value',
    sensitive_keys: %w[smtp_password slack_webhook_url] },
  { key_column: 'key',  value_column: 'value',
    sensitive_keys: %w[stripe_access_token oauth_token] }
]
```

Behavior:

| Response shape                                                        | EAV redaction applies when                                          |
| --------------------------------------------------------------------- | ------------------------------------------------------------------- |
| `console_find` — `{record: {..., key: ..., value: ...}}`              | `record[key_column]` ∈ `sensitive_keys` → `record[value_column] = "[REDACTED]"` |
| `console_sample`, `console_recent` — `{records: [{key:, value:}, ...]}` | Per-row — each record is evaluated against every configured pattern |
| `console_sql`, `console_query` — `{columns: [...], rows: [[...]]}`    | Positional — `key_column` and `value_column` resolved to indexes once, per row lookup afterwards |
| `console_pluck` — `{columns: [...], values: [[...]]}`                 | Same positional logic as `rows`                                     |

A pattern is skipped silently when its `key_column` or `value_column` is absent from the current `columns` header, so unrelated queries pay nothing for the configuration. Comparison is case-sensitive and coerces the key cell through `to_s` before matching, so `:stripe_access_token` and `"stripe_access_token"` both fire.

`console_redacted_columns` and `console_redacted_key_values` run in a single pass — configure both for apps that store credentials in both dedicated columns (e.g. `crypted_password`) and EAV rows (e.g. `authorizations.value`).

### Bridge mode vs embedded: `console_sql` / `console_query` posture

**Embedded mode** (Options A–C) lets you gate the Tier 4 read tools via
`console_embedded_read_tools`. When that flag is `false` (the default),
`console_sql` and `console_query` return `"unsupported_in_embedded"`
without ever touching ActiveRecord.

**Bridge mode** (Option D) does **not** respect `console_embedded_read_tools`.
Those tools are part of the bridge's standard surface as soon as the
bridge process boots. Your only guards in bridge mode are the ones that
always run:

1. `SqlValidator` rejects DML/DDL and most administrative keywords
   (`DO`, `SET`, `LISTEN`, `NOTIFY`, `CALL`, `LOAD`, `VACUUM`,
   `PREPARE`, transaction control, and `EXPLAIN ANALYZE`) at the string
   level.
2. `TableGate` refuses any SQL, model, or join that touches a
   `console_blocked_tables` entry.
3. `SafeContext` wraps every request in a rolled-back transaction with
   a short statement timeout. **It does NOT cover async side effects** —
   ActiveJob `perform_later`, ActionMailer `deliver_later`, direct HTTP
   egress, `Thread.new`-spawned work, `after_rollback` callbacks, and
   writes through a different shard all execute as live. Treat the
   Console MCP as an admin-trust boundary, not a sandbox.
4. `CredentialScanner` + column/EAV redaction scrub results.

If your threat model needs embedded-mode read-tool gating, deploy via
Options A–C and leave `console_embedded_read_tools = false`. Bridge mode
is appropriate when the host runs in a trusted admin context and you
need the full 31-tool surface.

### Unlocking `console_sql` / `console_query` in embedded mode

By default the embedded executor (Options A–C) blocks the Tier 4 read tools `console_sql` and `console_query` — they return an `"unsupported_in_embedded"` error pointing at this section. To enable them, set `console_embedded_read_tools = true` in `Woods.configure`:

```ruby
# config/initializers/woods.rb
Woods.configure do |config|
  config.console_mcp_enabled           = true     # mount the Rack middleware via Railtie
  config.console_mcp_path              = '/mcp/console'
  config.console_embedded_read_tools   = true     # unlock console_sql / console_query
  config.console_redacted_columns      = %w[password_digest encrypted_password api_key token]
end
```

This flag flows through to both the Rack middleware (Option C) and the stdio transports (Options A and B) automatically. To override per-mount (e.g., enable it on one mount but not another), pass `embedded_read_tools:` directly:

```ruby
Rails.application.config.middleware.use \
  Woods::Console::RackMiddleware,
  path: '/mcp/console',
  embedded_read_tools: true
```

Security posture with the flag on:

| Layer | What it enforces |
|-------|------------------|
| `SqlValidator` denylist | Rejects INSERT / UPDATE / DELETE / DROP / TRUNCATE / ALTER / CREATE / REPLACE / UNION / multi-statement / comment-hidden injections before any DB interaction. Only `SELECT` and `WITH…SELECT` make it through. |
| `SafeContext` rollback | Every request runs inside a database transaction that is always rolled back, so even side-effecting reads (functions, settings) cannot persist. |
| Per-request connection pooling | Each HTTP request draws a fresh connection from `ActiveRecord::Base`'s pool — no shared mutable state between requests. |

These three layers make `embedded_read_tools: true` safe for read-only workloads. If your threat model requires stricter process isolation, keep the flag off and use the bridge architecture (Option D) instead, which runs the executor in a separate process.

All three embedded transports (Options A, B, and C) honour `console_embedded_read_tools` from `Woods.configure` — stdio rake, rails runner, and Rack middleware each read the flag at startup.

---

## Safety Model

The Console MCP ships with a five-layer defense-in-depth stack. Each layer is independently tunable and each runs regardless of transport (stdio, Docker, HTTP, bridge) — a misconfigured or disabled layer falls through to the next.

| # | Layer | Knob | Fires at | Purpose |
|---|-------|------|----------|---------|
| 0 | Feature gate | `console_mcp_enabled` | Process start / request entry | Master on/off switch — feature is inert until an operator opts in |
| 1 | Blocked tables | `console_blocked_tables` | Tool dispatch, before executor | Reject any tool call that touches a named table (model, table, or sql arg) |
| 2 | Credential scanner | `console_disabled_scanner_patterns` (`[:all]` to disable entirely) | After executor, before render | Content-shape redaction of credential-shaped strings anywhere in the response tree |
| 3 | Column + EAV redaction | `console_redacted_columns`, `console_redacted_key_values` | After executor, before Layer 2 | Identity-based redaction by column name and by key/value row shape |
| 4 | SqlValidator + SafeContext | built-in | Inside executor | SQL deny-list for `console_sql`; transaction-rollback for every request |

Layers 0–3 are configured via `Woods.configure`. Layer 4 is always on and has no knobs. Observability hooks — `console.table_gate.rejected` for Layer 1, `console.credential_scan.hits` for Layer 2 — emit structured log lines via `Woods::Observability::StructuredLogger` so operators can audit enforcement without scraping MCP wire traffic.

### Confirmation Gates

Tier 4 tools (`console_eval`, `console_sql`, `console_query`) and any state-mutating Tier 2/3 operations (e.g., `console_update_setting`, retrying a job via `console_job_find`) require explicit confirmation before the executor runs. `Woods::Console::Confirmation` evaluates the request against the configured mode (`:auto_approve` for programmatic use, `:callback` for custom policies) and raises `ConfirmationDeniedError` if the check fails. The confirmation outcome — tool name, params, and granted/denied status — is recorded in the audit log.

### Audit Log

`Woods::Console::AuditLogger` appends a JSONL entry for every Tier 4 tool invocation. Each line records the tool name, parameters, confirmation status, result summary, and a UTC timestamp. The log path is configured when building the server:

```ruby
Woods::Console::Server.build_embedded(
  audit_log_path: Rails.root.join('log/console_audit.jsonl'),
  # ...
)
```

This log is separate from the structured observability log lines (Layer 1/2 hooks) — it captures the full parameter set of every privileged call, giving operators an out-of-band audit trail independent of MCP wire traffic.

### Rolled-Back Transactions

Every tool invocation runs inside a database transaction that is **always rolled back**:

```ruby
@connection.transaction do
  set_timeout          # statement timeout before any query
  result = yield       # run the tool
  raise ActiveRecord::Rollback  # always roll back
end
```

This means:

- `console_eval` running `User.create!(...)` silently discards the write
- Any accidental mutation from a validation or callback is rolled back
- The database is left unchanged regardless of what the tool does

### Statement Timeout

SafeContext attempts a **5000ms** (5-second) timeout. Support depends on the
adapter and server; an unsupported setting is skipped and logged when a Rails
logger is available.

| Adapter | Mechanism | Scope |
|---------|-----------|-------|
| PostgreSQL | `SET LOCAL statement_timeout = '5000ms'` | Transaction-local; discarded on rollback |
| MySQL | `SET max_execution_time = 5000` | SELECT only; previous session value restored in `ensure` |
| MariaDB | `SET max_statement_time = 5.0` | Seconds; previous session value restored in `ensure` |
| SQLite / unrecognized family | No supported per-statement timeout | Do not rely on a query time limit |

Rollback remains active when a timeout setting is unsupported. Recognition of a
MySQL-family adapter alone does not establish that its server supports the
corresponding timeout variable.

### SQL Validation (Tier 4 `console_sql`)

`SqlValidator` rejects non-read-only SQL at the string level, before any database interaction:

- **Allowed:** `SELECT`, `WITH...SELECT`, `EXPLAIN`
- **Rejected prefixes:** `INSERT`, `UPDATE`, `DELETE`, `DROP`, `ALTER`, `TRUNCATE`, `CREATE`, `GRANT`, `REVOKE`
- **Rejected anywhere in query:** `UNION`, `INTO`, `COPY`
- **Rejected functions:** `pg_sleep`, `lo_import`, `lo_export`, `pg_read_file`, `pg_write_file`, `load_file`, `sleep`, `benchmark`
- **Rejected patterns:** multiple statements (semicolons), writable CTEs (`WITH ... AS (DELETE/UPDATE/INSERT ...)`), comment-hidden injections

### Model and Column Validation

Before any query runs, the model name is checked against the registry built from `ActiveRecord::Base.descendants`. Unrecognized model names raise `ValidationError` without touching the database. Column names are validated against the model's `column_names` before pluck, aggregate, and recent operations.

Scope hashes accept Ransack-style predicate suffixes (`_eq`, `_not_eq`, `_gt`, `_gteq`, `_lt`, `_lteq`, `_in`, `_not_in`, `_null`, `_not_null`, `_present`, `_blank`, `_matches`) — see the [cookbook](MCP_TOOL_COOKBOOK.md#scope-predicates) for the full table. Every column name in a suffixed key is validated before an Arel predicate is built, so SQL injection via column names is not possible.

---

## Troubleshooting

### MCP client shows no tools or "connection refused"

- **Rake/Docker:** Check that `cwd` in MCP config points to the Rails app root (where `Rakefile` lives).
- **HTTP:** Check that the Rails server is running and listening on the expected port. Try `curl http://localhost:3000/mcp/console` — a 200 or 405 means the middleware is mounted.
- **All modes:** Run `bundle exec rake woods:console` directly in a terminal. It should hang (waiting for MCP protocol input) rather than exit immediately. If it exits, check the error output.

### Rails boot noise breaks MCP protocol

The rake task redirects stdout to stderr before Rails boots specifically to prevent this. If you see JSON parse errors from the MCP client, check:

1. You are using `bundle exec rake woods:console`, not `rails runner exe/codebase-console` directly (the runner path handles this too, but via a different mechanism).
2. No `puts` or `print` calls run at boot in your initializers before the task can capture stdout.
3. Try running `bundle exec rake woods:console 2>/dev/null` to isolate — the MCP protocol output goes to stdout, Rails noise goes to stderr.

### Models not visible to `console_status`

`console_status` returns the list of models registered at startup. If a model is missing:

1. Check that it inherits from `ActiveRecord::Base` (not from an intermediate abstract class that doesn't itself inherit AR).
2. Check that `model.table_exists?` returns true — models for tables that don't exist are excluded.
3. Check that `eager_load!` succeeds. If your app has a directory that fails to load (e.g., `app/graphql/` requiring an uninstalled gem), Zeitwerk may abort early and skip models defined later alphabetically. Look for `NameError` in the boot output.

### `console_sql` rejects my query

`SqlValidator` is conservative by design. If a valid read-only query is rejected:

- `UNION` in any position is blocked — use `console_query` with joins instead.
- `EXPLAIN` is allowed; `EXPLAIN ANALYZE` runs the query and is also allowed.
- Queries with semicolons are blocked even if the second statement is a comment — strip trailing semicolons.

### Tier 2–4 tools return "unsupported in embedded mode"

The embedded executor (used in Options A–C) implements the 9 Tier 1 tools plus, when opted in, the two Tier 4 read tools `console_sql` and `console_query`.

- For `console_sql` and `console_query`: pass `embedded_read_tools: true` when mounting `Woods::Console::RackMiddleware` (see [Unlocking `console_sql` / `console_query` in embedded mode](#unlocking-console_sql--console_query-in-embedded-mode)).
- For everything else (`console_diagnose_model`, `console_eval`, domain-aware Tier 2 tools, Tier 3 analytics): switch to the bridge architecture (Option D) — the embedded executor does not implement those tools.

### `console_eval` opt-in (`WOODS_CONSOLE_UNSAFE_EVAL`)

`console_eval` is disabled by default and returns `error_type: "eval_disabled"` on every embedded-executor transport (Options A–C). Opting in is a deliberate, five-step configuration — the server fails closed on any missing step.

**The five controls (all mandatory; partial wiring is rejected at boot):**

| # | Control | Enforced by |
|---|---|---|
| 1 | Env / config flag dual-gate | `ENV['WOODS_CONSOLE_UNSAFE_EVAL'] = 'true'` OR `config.console_unsafe_eval_enabled = true`. Explicit config wins over env in either direction. |
| 2 | Production refusal | `Server.enforce_unsafe_eval_contract!` raises `Woods::ConfigurationError` when the flag is on and `Rails.env.production?` returns true. Non-negotiable. |
| 3 | AST denylist | `Woods::Console::EvalGuard#check!` rejects credentials, reflection escapes, network, shell execution, and credential-file reads before any Ruby runs. |
| 4 | Human-in-the-loop approval | `Woods::Console::Confirmation` — required collaborator. The server refuses to boot with the flag on unless one is supplied. |
| 5 | JSONL audit log | `Woods::Console::AuditLogger` — required collaborator. Every outcome (guard-refused, denied, ok, error) writes one line with `CredentialScanner` redaction on the payload. |

Every call runs inside a `SafeContext` transaction that rolls back at completion, and is wrapped in `Timeout.timeout(1..30s)`.

#### Minimal opt-in example

```ruby
# config/initializers/woods_console.rb
require 'woods/console/confirmation'

# A real deployment should route this through an approval UI — the example
# below deny-by-default so the gate never passes silently.
slack_approval = Woods::Console::Confirmation.new(
  mode: :callback,
  callback: ->(req) { SlackApproval.request(req[:tool], req[:description]) }
)

Rails.application.config.middleware.use \
  Woods::Console::RackMiddleware,
  path: '/mcp/console',
  embedded_read_tools: true,
  unsafe_eval_confirmation: slack_approval,
  unsafe_eval_audit_log_path: Rails.root.join('log/console_audit.jsonl').to_s
```

Set `WOODS_CONSOLE_UNSAFE_EVAL=true` in the runtime environment (never in a committed dotenv file). The boot banner on stderr confirms the flag is active.

#### What each control catches

| Threat | Caught by |
|---|---|
| `Rails.application.credentials.stripe.secret_key` | EvalGuard (`DENIED_CALL_CHAINS`) |
| `ENV['AWS_SECRET_ACCESS_KEY']` | EvalGuard (`DENIED_CONSTANTS`) |
| `File.read('config/master.key')` | EvalGuard (`CREDENTIAL_FILE_READERS`) |
| `` `rm -rf /` `` / `%x{...}` / `system(...)` / `exec(...)` | EvalGuard (textual backtick check + `DENIED_REFLECTION`) |
| `Thread.new { ... }` / `Fiber.new { ... }` | EvalGuard (threading escapes `SafeContext`) |
| `Marshal.load(...)` / `YAML.unsafe_load(...)` | EvalGuard (deserialization) |
| Writes to application data | `SafeContext` rollback (transaction always rolled back) |
| Infinite loops / runaway compute | `Timeout.timeout` (1–30s clamp) |
| Novel credential pattern that bypasses the guard | Operator responsibility — adjust EvalGuard denylist; the audit log records the attempt regardless. |

Operator responsibilities not covered by the gem: routing the approval callback to a real human, rotating the audit log, and alerting on repeated guard refusals.

### Slow first request on HTTP/Rack middleware

The middleware lazy-initializes the MCP server on the first request, which includes `Rails.application.eager_load!`. This can take several seconds on large apps. Subsequent requests are fast. If you want to pre-warm, call a health check endpoint that touches the middleware path at app startup.

### Timeout errors on large models

The default statement timeout is 5000ms (5 seconds). If you are hitting timeouts on models with millions of rows, use `scope` to narrow the query:

```
console_count(model: "Order", scope: { status: "pending" })
```

The timeout is set per-transaction in `SafeContext` and is not currently configurable via `Woods.configure`. To change it, pass `timeout_ms:` to `SafeContext.new` directly if you are constructing the server programmatically.

## 1.6.4 maintenance compatibility

This security patch preserves the legacy tool registry, opt-in evaluation
controls and existing SQL function policy. It does not add v2 extraction or
configuration features. No index or database schema migration is required.

Raw SQL refuses genuinely unknown adapter families and ambiguous protected
results. Adapter ancestry recognizes PostgreSQL subclasses before display names;
structured Tier-1 reads remain available on other adapters. EAV policy compares
both stored and cast key spellings and also protects predicates and ordering.
Use explicit scalar projections or structured reads when a query is refused.

PostgreSQL Unicode-escaped identifiers are refused by `console_sql` before
execution. Use ordinary identifiers or standard quoted identifiers instead;
structured query tools are unaffected by this syntax restriction.

HTTP origins are validated once at startup; malformed explicit entries now name
the offending value and refuse boot. Correct those entries and restart instead
of disabling guards. Explicit lists replace default browser origins, while unset
lists retain the existing loopback defaults. See
[origin matching](MCP_HTTP_TRANSPORT.md#browser-origins-dns-rebinding-defense).
Restart MCP processes after upgrading so their authentication, origin and cache
state reflects the new code. Rolling back restores the affected behavior.

### Read policy compatibility

These rules describe the security-patch source; verify the installed revision
and loaded gem path until its release is published.

- **Column alias lists:** when either `console_redacted_columns` or
  `console_redacted_key_values` is nonempty, `console_sql` refuses relation
  and CTE column alias lists before execution, including lists on base tables,
  derived tables, parenthesized `VALUES` sources and table functions. This applies
  even when the selected names are not protected and independently of function
  validation. Ordinary relation
  aliases, CTEs without column lists and allowed scalar functions remain subject
  to the normal SQL policy. Use explicit, unaliased protected columns or a
  structured Console tool.
- **Conservative typed masking:** EAV type lookup matches the final source-table
  name case-insensitively and includes every matching registered model, even
  across schemas. Any matching type can cause masking. This deliberately may
  mask extra values when table names differ only by case or share that final
  name; qualifying the table does not narrow that type set.
- **Exact sensitive values:** `sensitive_keys` compares the stored and cast key
  values with exact case after string conversion. Configure their actual raw or
  cast spelling. `CredentialIndex` also matches credential substrings with exact
  case; it does not decode hexadecimal binary output such as PostgreSQL `bytea`.
  Binary cells have no general text-scanning guarantee: non-UTF-8 data can fail
  JSON normalization before scanning. Put binary secret columns in
  `console_redacted_columns` so they are masked before serialization.
- **Adapter boundary:** raw `console_sql` requires PostgreSQL, MySQL-family
  (including Mysql2, MariaDB and Trilogy), or SQLite classification. Compatible
  subclasses are recognized by ancestry. Unknown families receive a validation
  refusal for raw SQL; structured tools remain available under their normal
  gates. See [statement timeouts](#statement-timeout) for adapter limits.
- **Legacy SQL functions:** 1.6.4 retains `DANGEROUS_FUNCTIONS`, a denylist;
  it does not adopt the 2.x read-only function allowlist. Table, projection and
  output controls enforce their own policies independently of function checks.
- **Select entries:** 1.6.4 splits comma-combined `console_query` select entries
  before validation. 2.x refuses combined entries; use one expression per array
  entry for compatibility with both lines. Execution and typed redaction use
  the same validated projection on all patched lines.
- **Association counts:** polymorphic `belongs_to` counts remain unsupported
  on this maintenance line and fail closed with a generic execution error.
  The 2.1 functional correction is not included in this backport.

Retrieval context namespace rotation retires entries for normal TTL or backend
eviction; disabling both can retain them indefinitely. See
[context cache isolation](CONFIGURATION_REFERENCE.md#retrieval-context-cache-isolation).


## Unreleased maintenance controls

### Response budgets (1.6.5)

Check the installed revision before relying on these controls; released
2.1.0, 2.0.1 and 1.6.4 predate them. The default nine tools and the optional
SQL/query tools share the same response budget.

| Setting | Default | Meaning |
| --- | ---: | --- |
| `console_sql_default_limit` | 1000 | SQL rows when `limit` is omitted; explicit limits still have a 10000 maximum. |
| `console_max_value_bytes` | 65536 | Whole string/symbol value limit in bytes (64 KiB). |
| `console_max_response_bytes` | 4194304 | Materialized/encoded tool-result budget in bytes (4 MiB). |

All settings require positive integers; the SQL default cannot exceed 10000.
Invalid settings refuse Console construction. Stdio checks these at startup;
HTTP builds Console lazily and refuses its first request if settings are invalid.
Restart Console after changes.
An oversized value becomes a `value_omitted` object with reason
`max_value_bytes` and `limit_bytes`; it does not expose a prefix. Oversized
field names or SQL headers refuse instead of changing field identity. Large
collections, excessive nesting, or oversized encoded results return
`response_budget_exceeded`; narrow columns, `limit`, or scope. A small,
content-free refusal is exempt from the data budget so even a tiny configured
limit can be reported.

SQL's row cap preserves the original projection and ordering. Woods fetches
at most `limit + 1` rows and returns at most `limit`, with `limit`, `truncated`
and `row_limit_applied: true` in the result. `truncated` means the caller's query
had more rows than the response cap; it does not estimate a database-wide total.
A smaller literal SQL `LIMIT` remains effective. A larger one is capped.
Both the original and exact capped statement pass the complete SQL policy.
Literal `LIMIT n`, optional literal `OFFSET n`, SQLite/MySQL `LIMIT offset, n`,
and PostgreSQL `LIMIT ALL`/offset-first forms are supported. Other row-count
expressions, `FETCH` and executable comments receive a typed refusal; use a
literal `LIMIT` instead. SQLite results with ambiguous suffixed protected column
names are refused, including when the caller supplies the subquery. The request's `limit` must be an integer from 1 to 10000.
Plain `EXPLAIN` now accepts an otherwise valid `limit` but does not apply it;
its result states `row_limit_applied: false` and still obeys byte limits.
These checks do not enable `EXPLAIN ANALYZE` or relax redaction/SQL policy.

Column/EAV redaction runs before values are omitted, and runs again after
serializer normalization. Byte checks bound later scanning and rendering;
JSON escaping and the final encoded MCP tool result count toward the budget.
The SDK's modern `resultType` discriminator is reserved even for legacy
clients. The surrounding JSON-RPC envelope is not included. This is not a process
memory ceiling: database drivers materialize cells before these checks, the
first redaction pass sees those cells, and custom serializers can allocate
before their output can be checked. Prefer narrow columns for large blobs.
Sparse Markdown tables are checked for row-by-column expansion before rendering.
These are per-request limits, not cumulative caller allowances, ingress limits,
or CPU/database memory containment. The shared stdio encoding guard is a
separate control, not a byte-size cap.

### SQL identity and fetch limits in 1.6.5

Woods 1.6.5 additionally refuses SQLite parameter tokens
outside quoted text and comments. `console_sql` has no bind-parameter interface;
use the structured tools for parameterized scopes. Qualified single-quoted
identifiers are refused; use ordinary bare or double-quoted identifiers. It rejects unterminated block
comments before applying a fetch limit. Ordinary closed comments and trailing
line comments remain supported.

When column or EAV protection is configured, positional ordering/grouping that
cannot be resolved across a wildcard projection is refused, including mixed
wildcard/explicit lists. SQLite `rowid`, `_rowid_`, and `oid` references are also
refused because they can alias a protected primary key. This conservative rule
includes physical columns shadowing those names and `WITHOUT ROWID` tables;
use other declared columns or structured tools. No schema-aware alias resolution
is claimed. Numeric suffixes on protected physical column names also participate
in ambiguous SQLite result-header refusal; output headers are never renamed.

These checks do not provide a sandbox, tenant isolation, human approvals, or
control over data after a client receives it. Console remains an explicitly
enabled tool for trusted application operators.


### Diagnostic log protection (1.6.5)

The diagnostic-scanning repair applies credential-index and pattern scanning
before Woods logs executor errors, unexpected dispatch failures, or skipped
model introspection. Introspection failures emit a warning and leave other
models available. Each message field is capped at 8 KiB; oversized fields are
replaced entirely with a `DIAGNOSTIC_OMITTED` notice, so no unscanned prefix is
logged. A scanner failure produces `REDACTION_FAILED` rather than raw text.
Client error wording is unchanged.

`Server.rebuild_credential_index` refreshes the live diagnostic scanners as well
as response scanners. Removed credential values remain protected for one
rotation window, until the next changed credential snapshot. This also applies
to scanners created after a refresh when their freshly read credential set
matches the active current set. A genuinely different credential set requires
an explicit successful rebuild to advance the shared window. Values two rotations back are no longer
held; use persistent column/EAV policies when old records retain such values. Diagnostic pattern scanning stays
on even when response patterns are disabled; disabling credential defense also
disables the credential index for diagnostics.

This protects Woods-owned diagnostics, not application loggers, Active Record
SQL logging, database logs or third-party middleware. Those require their own
logging policy. The repair is not included in 2.1.0, 2.0.1 or 1.6.4; verify the
installed revision before relying on it.


Console work uses its own rollback boundary (`requires_new: true`) on the leased connection, including a savepoint inside an ambient transaction. It preserves caller work, but cannot undo effects on other connections or external services. Ordinary JOIN/USING clauses retain their relation identity; configured redaction remains enforced.
