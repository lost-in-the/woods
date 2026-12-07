# Woods Diagnosis: Retrieval, Embeddings & Storage

Read this reference only when structural MCP tools work and `codebase_retrieve`, embeddings,
vector/metadata stores, or snapshots fail.

## 1. Retrieval mode & corpus checks

- Check `woods_status.retriever.mode` and `retriever.corpus` first. Structural `ready` and
  bootstrap `hydrated` do not prove embeddings exist; `null` counts mean unknown, not zero.
- **`empty_index`:** Embeddings have not been generated yet. Run `woods:embed` or explicitly opt
  into provider-free lexical mode (`WOODS_RETRIEVAL_MODE=lexical` in the MCP server's `env`, then
  restart — semantic provider failure never silently falls back to lexical).
- **Lexical mode errors:** Validate or re-extract the published structural index; adding API keys
  cannot repair a corrupt lexical index.
- **Tuning:** `similarity_threshold` is inert; tune via query, `types`, `packages`/`source_paths`,
  and `budget` (not `limit`). Standalone `woods-mcp` does not read the Rails initializer's default
  token budget from the snapshot.

## 2. Embedding providers & vector dimensions

- **OpenAI:** Verify the key is present in the environment without printing it. Fixed-width `ada`
  models reject explicit `dimensions`; Woods `>= 2.1` scopes embedding caches to provider settings.
- **Ollama:** Verify the daemon is reachable and the model is pulled locally. Woods `>= 2.1`
  splits complete prefixed inputs and sends `truncate: false`; check
  [EMBEDDING_MODELS.md](https://github.com/lost-in-the/woods/blob/v2.2.0/docs/EMBEDDING_MODELS.md#why-num_ctx-isnt-enough)
  for context limits rather than assuming a tokenizer gem is exact.
- **Injected provider (`requires_host_provider`):** Configure the matching host provider explicitly
  or select lexical mode; never strip the marker or copy credentials into `woods.json`.
- **Dimension mismatch / pgvector:** Rebuild into a store matching the model width (pgvector
  `1..2,000`); never bypass dimension preflight.
- **`Embedding input incomplete` / `WOODS_ALLOW_PURGE`:** Repair the named extraction artifact or
  re-extract first. Never set `WOODS_ALLOW_PURGE=1` to bypass integrity errors or without explicit
  user approval. Source-empty units intentionally keep metadata without vectors.

## 3. SQLite metadata, `:local` reload & snapshots

- **Stale SQLite rows or missing type filters after restart:** Woods `>= 2.1` reconciles deleted
  units on full `woods:embed` and hydrates vector type filters from SQLite on restart.
- **`:local` reload returns degraded:** Snapshot vectors and SQLite metadata cannot refresh
  atomically together — restart `woods-mcp` after `woods:embed` (write access alone does not fix
  this).
- **Metadata leaking across worktrees:** Compare `WOODS_OUTPUT`, `config.output_dir`, and explicit
  `metadata_store_options[:database]` (an explicit database path overrides `WOODS_OUTPUT`).
- **Restored snapshots not visible:** `woods:clean` deletes snapshot history inside the output
  dir. `WOODS_SNAPSHOTS=true` prefers SQLite and does not auto-import JSON snapshots; use an
  explicit `JsonSnapshotStore` reader when inspecting legacy JSON backups.

References: [RETRIEVAL_GUIDE.md](https://github.com/lost-in-the/woods/blob/v2.2.0/docs/RETRIEVAL_GUIDE.md),
[CONFIGURATION_REFERENCE.md](https://github.com/lost-in-the/woods/blob/v2.2.0/docs/CONFIGURATION_REFERENCE.md).
