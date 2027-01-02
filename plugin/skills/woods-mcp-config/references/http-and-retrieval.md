# Woods MCP: HTTP Transport, Retrieval Modes & Freshness Roots

Read this reference when configuring HTTP transport (`woods-mcp-http`), lexical or hybrid LTR
retrieval, or relocated source roots.

## 1. HTTP transport & origin policy (requires explicit approval)

- HTTP transport (`woods-mcp-http`) expands network exposure; enable only when explicitly approved.
- On Woods `>= 2.0.1`, HTTP preflight and the MCP SDK share one captured origin policy. List each
  allowed browser origin literally (scheme + host + port, no whitespace, no wildcards); explicit
  lists replace browser defaults. Preserve the real `Host` header behind reverse proxies and
  never disable SDK DNS-rebinding checks.
- Invalid origin entries (including bad encoding) fail fast at boot with one diagnostic line and
  exit code `2`. Fix the named entry and restart, then verify both preflight and authenticated
  requests.
- References: [MCP_HTTP_TRANSPORT.md](https://github.com/lost-in-the/woods/blob/v2.2.0/docs/MCP_HTTP_TRANSPORT.md)
  (and [1.6.4 HTTP compatibility](https://github.com/lost-in-the/woods/blob/v1.6.4/docs/MCP_HTTP_TRANSPORT.md#origin-configuration-compatibility)
  for 1.6 apps).

## 2. Explicit lexical retrieval (`WOODS_RETRIEVAL_MODE=lexical`)

Verify the installed gem exposes `Woods::Configuration#retrieval_mode`, set
`WOODS_RETRIEVAL_MODE=lexical` in the MCP server's `env`, restart the server, and verify
`woods_status.retriever.mode == "lexical"`. Putting this only in a Rails initializer has no effect
on standalone `woods-mcp`.

## 3. Hybrid LTR retrieval (`WOODS_RETRIEVAL_MODE=hybrid_ltr`)

Run this capability check in the MCP server's bundle before enabling hybrid LTR mode.

```bash
bundle exec ruby -e '
  require "woods"
  puts Gem.loaded_specs.fetch("woods").full_gem_path
  Woods::Configuration.new.retrieval_mode = :hybrid_ltr
'
```

If the check fails, leave hybrid LTR disabled.
For a Git checkout, record the printed gem path and the revision from `git rev-parse HEAD` in that directory.
Configure the embedding provider and run `woods:embed` in the application.
Set `WOODS_RETRIEVAL_MODE=hybrid_ltr` in the MCP server's `env` and restart the server.
Confirm that `woods_status.retriever.mode` and `woods_status.features.retrieval_mode` both report `hybrid_ltr`.

Check `woods_status.retriever.corpus.state` separately.
Expect `nonempty` when both stores report local counts and contain records.
Qdrant and pgvector can report `unknown` because Woods does not query remote stores for counts.
In that case, check the configured Qdrant collection or pgvector table for records.
Run `codebase_retrieve` with a question about a known indexed unit and inspect the returned sources.
A lexical match alone cannot confirm that vectors exist.

When `max_context_tokens` is unset, hybrid LTR defaults to `3800` tokens unless a call passes `budget`.

## 4. Relocated source roots (`WOODS_SOURCE_ROOT`)

When an index was extracted in a container (`/app`) and read on the host:
- On Woods 2.2+, the reader automatically re-resolves the owning checkout (`root_source: re_resolved`)
  and checks `config/application.rb` first to verify identity.
- To name the host checkout explicitly (overriding both recorded and re-resolved roots), set
  `WOODS_SOURCE_ROOT=/path/to/host/checkout` in the MCP server's `env`.
- Never publish `.source-inputs.key` or relax its permissions. See
  [SOURCE_FRESHNESS.md](https://github.com/lost-in-the/woods/blob/v2.2.0/docs/SOURCE_FRESHNESS.md).
