# Configuration Reference

All configuration is done via the `Woods.configure` block, typically in `config/initializers/woods.rb`.

```ruby
Woods.configure do |config|
  config.output_dir = Rails.root.join('tmp/woods')
  config.max_context_tokens = 8000
  # ...
end
```

## Options index

- [Common configuration patterns](#common-configuration-patterns)
  - [CI-only extraction (skip framework sources)](#ci-only-extraction-skip-framework-sources)
  - [Docker extraction with environment-based paths](#docker-extraction-with-environment-based-paths)
  - [Environment-conditional embedding provider](#environment-conditional-embedding-provider)
- [Core options](#core-options)
- [Embedding options](#embedding-options)
  - [OpenAI embeddings](#openai-embeddings)
  - [Ollama embeddings](#ollama-embeddings)
  - [Fake embeddings (CI / sandboxes / offline hosts)](#fake-embeddings-ci--sandboxes--offline-hosts)
  - [Injecting a provider object](#injecting-a-provider-object)
- [Storage options](#storage-options)
  - [pgvector (PostgreSQL)](#pgvector-postgresql)
  - [Qdrant](#qdrant)
  - [SQLite metadata](#sqlite-metadata)
  - [In-memory metadata](#in-memory-metadata)
- [Retrieval cache options](#retrieval-cache-options)
- [Deployment shapes](#deployment-shapes)
  - [Shape 2 setup (`:shared_filesystem`)](#shape-2-setup-shared_filesystem)
- [Presets](#presets)
- [Pipeline options](#pipeline-options)
- [Session tracer options](#session-tracer-options)
- [Gem indexing](#gem-indexing)
- [Extractors](#extractors)
  - [Component directories](#component-directories)
  - [Event patterns](#event-patterns)
  - [Source-reference callers](#source-reference-callers)
- [Console MCP options](#console-mcp-options)
- [Environment variables](#environment-variables)
  - [Index server (`woods-mcp` / `woods-mcp-http` / `woods-mcp-start`)](#index-server-woods-mcp--woods-mcp-http--woods-mcp-start)
  - [Rake tasks](#rake-tasks)
  - [HTTP transport (`woods-mcp-http`)](#http-transport-woods-mcp-http)
  - [Console server (`woods-console-mcp`)](#console-server-woods-console-mcp)
  - [Watch daemon (`woods:watch`)](#watch-daemon-woodswatch)
  - [Extraction rake tasks](#extraction-rake-tasks)
  - [Exporters](#exporters)
- [Database compatibility](#database-compatibility)

## Common configuration patterns

### CI-only extraction (skip framework sources)

`config.extractors` is deprecated and cannot select a subset of extractors
(see [Extractors](#extractors) below). To speed up CI, skip the one extractor
that's actually optional instead:

```ruby
Woods.configure do |config|
  config.output_dir = Rails.root.join('tmp/woods')

  # In CI, skip Rails/gem framework source extraction for faster builds
  config.include_framework_sources = false if ENV['CI']
end
```

### Docker extraction with environment-based paths

```ruby
Woods.configure do |config|
  # Inside Docker, /app is the Rails root
  config.output_dir = ENV.fetch('WOODS_OUTPUT', Rails.root.join('tmp/woods'))
end
```

### Environment-conditional embedding provider

```ruby
Woods.configure do |config|
  # Use OpenAI in production/CI where the API key is set,
  # fall back to Ollama for local development (free, no API key needed)
  if ENV['OPENAI_API_KEY']
    config.embedding_provider = :openai
    config.embedding_model = 'text-embedding-3-small'
    config.embedding_options = { api_key: ENV['OPENAI_API_KEY'] }
  else
    config.embedding_provider = :ollama
    config.embedding_options = {
      model: 'nomic-embed-text',
      host: ENV.fetch('OLLAMA_URL', 'http://localhost:11434')
    }
  end
end
```

---

## Core options

Columns:

- **User-settable**: a direct `Woods.configure { |c| c.<option> = ... }` writes the value verbatim.
- **Preset-derived**: set by `Builder.preset_config(:local | :shared_filesystem | :postgresql | :production)` as a group. You can override any preset value afterwards in the `configure` block, later writes win.
- **Computed**: derived from other options at read time (or at `build_*` time by `Woods::Builder`). Writing directly has no effect; change the inputs instead.

| Option | Type | Default | Role | Description |
|--------|------|---------|------|-------------|
| `output_dir` | Pathname/String | `Rails.root.join('tmp/woods')` | user-settable | Directory where extracted data is written |
| `extractors` | Array&lt;Symbol&gt; | `[:models, :controllers, :services, ...]` | deprecated, inert | Does not select which extractors run. Assigning it warns once; removed in Woods 3.0. See [Extractors](#extractors) below. |
| `pretty_json` | Boolean | `true` | user-settable | Format extracted JSON with indentation |
| `retrieval_mode` | Symbol | `:semantic` | user-settable | `:semantic` uses configured embeddings; explicit `:lexical` ranks published text without a provider/vector store. See [retrieval modes](RETRIEVAL_GUIDE.md#embedding-free-lexical-retrieval). |
| `max_context_tokens` | Integer | `8000` | user-settable | Default context-assembly token budget captured when a retriever is built; per-call budget overrides it |
| `similarity_threshold` | Float | `0.7` | deprecated, inert | Accepted for compatibility; setting it warns. It does not filter or change retrieval ranking |
| `context_format` | Symbol | `:markdown` | user-settable | Output format for retrieval: `:claude`, `:markdown`, `:plain`, `:json` |
| `include_framework_sources` | Boolean | `true` | user-settable | Extract Rails and gem source code |
| `concurrent_extraction` | Boolean | `false` | user-settable | Enable parallel extraction (experimental) |
| `vector_store` / `metadata_store` / `graph_store` / `embedding_provider` | Symbol | n/a | preset-derived | Adapter types. Set by presets; override individually to mix stacks. |
| chars-per-token ratio (used by ContextAssembler, TextPreparer, Builder, cost_model) | Float | `4.0` (OpenAI) / `1.5` (Ollama) | computed | A sizing estimate derived from the active provider via `Woods::TokenUtils.chars_per_token_for(...)`, not a proof of token count. Complete embedding admission uses the provider-specific bound described below. |

## Embedding options

| Option | Type | Default | Description |
|--------|------|---------|-------------|
| `embedding_provider` | Symbol or Object | n/a | Embedding backend: `:openai`, `:ollama`, `:fake` (deterministic, offline, see below), or an already-constructed provider object responding to `#embed`/`#embed_batch` |
| `embedding_model` | String | `'text-embedding-3-small'` | Model name for the embedding provider |
| `embedding_options` | Hash | `nil` | Provider-specific options (see below) |

### OpenAI embeddings

```ruby
config.embedding_provider = :openai
config.embedding_model = 'text-embedding-3-small'
config.embedding_options = {
  api_key: ENV['OPENAI_API_KEY'],
  dimensions: 1536
}
```

`dimensions:` explicitly requests an output width; use it to reduce a
`text-embedding-3-small` or `text-embedding-3-large` vector. The legacy singular
`dimension:` remains an alias for this explicit request; if both are supplied,
they must agree. `expected_dimensions:` records an expected output width
without requesting a reduction. Standalone snapshot restoration uses that
separate channel. Provider responses must match the expected width before
Woods accepts them.

`text-embedding-ada-002` has a fixed width of 1,536. A matching declared width
is accepted without sending the API's unsupported `dimensions` parameter;
other widths are refused before a request.

Embedding snapshots store observed `dimension` separately from
`requested_dimensions`. Standalone readers restore both. For legacy snapshots
without the latter field, Woods restores a reduction only when the model is
exactly `text-embedding-3-small` or `text-embedding-3-large` and the recorded
width is below that model's native width. It does not infer support for
reductions from arbitrary model names. Store and snapshot width checks still
apply; changing models or widths requires rebuilding a compatible vector store.

OpenAI embedding batches are sent in slices of at most 36 texts, preserving
input order. For inputs within the API's 8,192-token per-text limit, this stays
below both the 2,048-input limit and the 300,000-token total request limit.
See the [OpenAI embedding request contract](https://developers.openai.com/api/reference/resources/embeddings/methods/create).
Woods retains its conservative 8,191-token chunking ceiling; slicing does not
make an individually oversized text valid. This bound avoids relying on token
estimates and adds HTTP requests for batches containing many short chunks.
All slices must validate, including consistent vector dimensions, before the
provider returns any vectors for the batch. Ollama and custom providers keep
their existing batching behavior.

### Ollama embeddings

```ruby
config.embedding_provider = :ollama
config.embedding_options = {
  model: 'nomic-embed-text',
  host: 'http://localhost:11434'
  # num_ctx: 2048  # Optional override, see below
}
```

The provider reads `model:`, `host:`, and `num_ctx:` from `embedding_options`. `num_ctx` is auto-selected from a per-model registry (`nomic-embed-text` → 2048, `bge-m3` → 8192, `mxbai-embed-large` → 512, `snowflake-arctic-embed` → 512, `snowflake-arctic-embed2` → 8192, `all-minilm` → 512). Unknown models fall back to 2048, matching Ollama's conservative embedding default. Set `num_ctx:` explicitly only when running a model with a known-larger native context that isn't in the registry yet.

An explicit `dimensions:` option (or its legacy `dimension:` alias) is sent to
Ollama and requires server/model support. A stored width is restored through
`expected_dimensions:` instead.
Discovering a width through a probe never adds `dimensions` to later requests.

**Why `num_ctx` is capped at the native context.** Ollama has an open regression ([ollama/ollama#14186](https://github.com/ollama/ollama/issues/14186)) where `options.num_ctx` does not lift the effective ceiling on `/api/embed` for models whose native context is smaller than the override. Woods advertises the native ceiling so the chunker sizes inputs to what Ollama will actually accept.

**Input counting (included in Woods 2.1).** Complete inputs include metadata
prefixes. Known OpenAI embedding models use a conservative byte upper bound;
Ollama/custom model counts remain estimates. Woods requests `truncate: false`
from Ollama and refuses/splits oversized inputs without dropping source.
Installing `tokenizers` no longer implicitly downloads BERT or establishes an
exact count for an unrelated model. A caller-supplied local tokenizer must match
the selected model. See the model guide for limitations.

See [EMBEDDING_MODELS.md](EMBEDDING_MODELS.md) for the full model comparison and the procedure for adding a new model to the registry.

### Fake embeddings (CI / sandboxes / offline hosts)

```ruby
config.embedding_provider = :fake
config.embedding_options = { dims: 128 }  # optional; default 128
```

`:fake` wires `Woods::Embedding::Provider::Fake`, a deterministic bag-of-words hashing provider that needs no network endpoint, so `rake woods:embed` and `rake woods:retrieve` run in CI, sandboxes, and offline hosts. Vectors are L2-normalized, so cosine similarity stays mechanically meaningful (texts sharing vocabulary rank closer), but they are **not semantically meaningful embeddings**: use `:fake` for pipeline smoke tests, never for production retrieval quality. It pairs with any configured store stack: `:in_memory` everywhere for a self-contained smoke run, or the same pgvector/Qdrant + SQLite stores a real provider would use (MySQL-backed hosts pair with Qdrant exactly as in the [backend matrix](BACKEND_MATRIX.md); the provider itself never touches the database).

### Injecting a provider object

Anything responding to `#embed` and `#embed_batch` can be assigned directly, it is used as-is and wrapped in the same retry/circuit-breaker resilience stack as the built-in adapters:

```ruby
config.embedding_provider = MyCompany::CustomEmbedder.new(endpoint: internal_url)
```

Included in Woods 2.1: snapshots capture the effective settings of injected
Ollama, OpenAI, and Fake instances, including through Woods' retry and embedding
cache wrappers. An injected instance takes precedence over unused
`embedding_options`. Ollama retains its model, host, context size, read timeout,
and vector settings; OpenAI and Fake retain their model and vector settings.
Capturing constructor settings makes no requests. When a live `provider:` is
passed to `ResolvedConfig.from_configuration`, its existing dimension-discovery
behavior remains available. The explicit request width remains separate from
the observed width.

API keys are never stored; standalone OpenAI restoration still requires
`OPENAI_API_KEY`. Only plain HTTP(S) origins can be persisted as Ollama hosts
(an optional trailing `/` is allowed). URLs containing user information, a path
prefix, query, or fragment are omitted and marked `requires_host_provider`.
Those components may be legitimate routing settings, but can also carry
credentials; Woods refuses to reconstruct a different endpoint by dropping them.
The same restriction applies when reading older snapshot endpoints.

**Reader compatibility:** snapshots marked `requires_host_provider` need a
supporting reader. Older schema-1 readers cannot enforce that marker and may
silently select defaults; do not use them for implicit restoration of these
snapshots. Ordinary built-in snapshots with non-secret settings remain
schema-1 compatible.

Custom providers and custom wrappers are also marked `requires_host_provider`;
Woods does not serialize arbitrary client state or infer a built-in from a custom
class name. Embedding in the configured host continues to work. To serve such a
snapshot semantically, provide an explicitly configured compatible provider in
the reader's host initializer. Implicit standalone restoration reports a
configuration error instead of choosing defaults. Explicit lexical retrieval
does not restore or call an embedding provider. Record the loaded revision
before relying on these snapshot improvements.

## Storage options

| Option | Type | Default | Description |
|--------|------|---------|-------------|
| `vector_store` | Symbol | n/a | Vector backend: `:in_memory`, `:pgvector`, `:qdrant` |
| `vector_store_options` | Hash | `nil` | Backend-specific connection options |
| `metadata_store` | Symbol | `:in_memory` when unset at embed time | Metadata backend: `:in_memory`, `:sqlite`. `woods:embed` applies the fallback before it records `woods.json`, so the snapshot and the metadata dump match the store the server boots. |
| `metadata_store_options` | Hash | `nil` | Backend-specific options |
| `graph_store` | Symbol | `:in_memory` when unset at embed time | Graph backend: `:in_memory`; the same embed-time fallback applies. |

Both metadata backends stamp each record with `updated_at`, and the stamp records the **last content change**: re-storing a record whose type and JSON text are unchanged leaves it untouched (SQLite issues no write and no journal fsync; a key-order-only difference counts as a change). The stamp is persisted (SQLite) and carried by the in-memory dump, but nothing in Woods reads it back: `find` and `search` strip it.

The indexer writes each embed batch's records inside one metadata-store transaction (one SQLite commit per batch of `batch_size` records; a batch whose embedding fails rolls its records back). The transaction spans the whole batch, provider call included, so the SQLite write lock is held for the batch's duration. The indexer is the store's only writer and pipeline runs serialise on the pipeline lock; in SQLite's rollback-journal mode an open write transaction does not block readers such as the Index Server's retrieval, only the commit itself does, within the connection's 5 s `busy_timeout`.

### pgvector (PostgreSQL)

```ruby
config.vector_store = :pgvector
config.vector_store_options = {
  connection: ActiveRecord::Base.connection,
  dimensions: 1536
}
```

Woods uses an HNSW index over pgvector's `vector` representation, which supports
**1–2,000 dimensions** ([pgvector's HNSW limits](https://github.com/pgvector/pgvector#hnsw)).
Included in Woods `2.0.0`: the adapter rejects wider dimensions before any
SQL, and `woods:pgvector` rejects invalid widths before writing a migration.
There is no automatic vector truncation or half-precision conversion.

The default `text-embedding-3-large` output is 3,072 dimensions. With pgvector,
explicitly request a supported provider output width, for example:

```ruby
config.embedding_model = 'text-embedding-3-large'
config.embedding_options = { dimensions: 1536 }
```

Keep the provider, `vector_store_options[:dimensions]` (when set), and generated
migration width equal. Changing a stored width requires a compatible new table
or an intentional index rebuild; changing the setting does not resize old data.
Use another backend if you need the full 3,072-dimensional output.

Requires the pgvector extension. Run the generator to create migrations:

```bash
bundle exec rails generate woods:pgvector
bundle exec rails db:migrate
```

### Qdrant

```ruby
config.vector_store = :qdrant
config.vector_store_options = {
  url: 'http://localhost:6333',
  collection: 'woods',
  dimensions: 1536,
  allow_private_hosts: true # explicit opt-in for trusted localhost/private URLs
}
```

### SQLite metadata

```ruby
config.metadata_store = :sqlite
config.metadata_store_options = {
  database: Rails.root.join('tmp/woods/metadata.sqlite3').to_s
}
```

Without an explicit `database` option, SQLite uses
`<output_dir>/metadata.sqlite3`. For `woods:embed` and
`woods:embed_incremental`, `WOODS_OUTPUT` overrides that directory together
with the index and embedding dumps. An explicit `database` path (including
`:memory:`) still takes precedence, so configure a separate path for each
worktree when overriding it. Existing databases at the old configured output
path are not moved or deleted; run `woods:embed` for the selected index after
upgrading to populate its default metadata database.

**Included in Woods 2.1:** embedding with dump-backed vectors reconciles the
complete SQLite identity inventory, including records without vectors and
same-name units with distinct types. A full rebuild removes vanished records,
including when the new corpus is empty. Incremental runs retain the existing
empty-input and 30% purge guards. Both modes still refuse incomplete extraction
input before changing stores. Standalone MCP opens the index's SQLite metadata
before restoring type filters on hydrated vectors, using that same metadata
store for retrieval. No database migration or embedding format change is required.

Requires the `sqlite3` gem in your host bundle. Rails apps backed by
MySQL or PostgreSQL won't have it by default, selecting `:sqlite`
without it raises `Woods::ConfigurationError` with install
instructions. For MySQL/Postgres-only hosts, use `:in_memory` (below)
unless cross-process metadata persistence matters.

### In-memory metadata

```ruby
config.metadata_store = :in_memory
```

Pure-Ruby hash-backed store with no external dependencies. For local vector
presets, embedding runs persist it as `metadata.msgpack` alongside `vectors.bin`
in the promoted dump; the index MCP server loads that snapshot at startup or
reload. Incremental embedding publishes changes to paths, dependencies, and
other unit metadata even when unchanged source needs no new embedding. A run
with no content or metadata changes keeps the existing dump and retention
window. Included in Woods `2.0.0`: a full `Indexer#index_all` run replaces
the published corpus even when a custom caller reuses in-memory vector and
metadata stores. Deleted units, including metadata-only records, are removed;
an empty full rebuild publishes an empty dump. Failed embedding leaves the
previous promoted dump and checkpoint intact. Incremental purge guards remain
unchanged. This is a reasonable default for hosts that don't bundle `sqlite3`.

## Retrieval cache options

The optional cache wraps both embedding-provider calls and assembled retrieval
contexts. It is disabled by default and is separate from the Index Server's
tool-result `_meta` cache hint.

| Option | Type | Default | Description |
|--------|------|---------|-------------|
| `cache_enabled` | Boolean | `false` | Enable embedding and retrieval-context caching in retrievers built by `Woods::Builder`. |
| `cache_store` | Symbol or `Woods::Cache::CacheStore` | `nil` | Cache backend: `:memory`, `:redis`, `:solid_cache`, or an already-constructed cache-store instance. Must be set when caching is enabled. |
| `cache_options` | Hash | `{}` | Backend constructor options and optional TTL overrides; see below. |

```ruby
# Process-local bounded cache
config.cache_enabled = true
config.cache_store = :memory
config.cache_options = {
  max_entries: 500,
  ttl: { embeddings: 86_400, context: 900 }
}

# Redis-backed cache
config.cache_store = :redis
config.cache_options = {
  redis: Redis.new(url: ENV.fetch('REDIS_URL')),
  default_ttl: 3_600,
  ttl: { embeddings: 86_400, context: 900 }
}
```

`:solid_cache` uses the same shape with `cache:` set to an
`ActiveSupport::Cache::Store`-compatible instance. `default_ttl` applies at the
Redis/Solid Cache store layer when a write supplies no TTL. The `ttl:` hash
overrides the wrapper defaults for `:embeddings` (24 hours) and `:context`
(15 minutes). `:memory` accepts `max_entries` (default 500); it ignores
`default_ttl` because each wrapper write supplies its domain TTL.

**Included in Woods 2.1:** retrieval contexts are scoped to one retriever
instance, including when Redis or Solid Cache is shared by applications or
worktrees. Restarting the retriever starts a fresh context namespace. Reload
retires only that instance's namespace, including results still in flight;
already running requests may finish against the previous corpus. Retired entries
expire according to their configured TTL or backend eviction; disabling both
can retain unused entries indefinitely. Embedding-vector caches are separate and survive context invalidation.

Embedding entries are scoped to the provider family, endpoint, model, requested
and declared widths, and relevant input options. Cache lookups never call a
provider's probing `dimensions` method. Keys contain hashes rather than raw
endpoint credentials or API keys. Malformed cached vectors and known-width
mismatches are refused. This configuration key format starts a fresh embedding
cache after upgrading; old entries expire under their existing TTLs.

Custom provider objects may expose a pure, JSON-compatible `cache_identity`
containing every setting that affects their vectors, plus a non-probing
`configured_dimensions` reader for width validation. Otherwise each cache
wrapper has its own namespace; cached vectors are still checked for valid
numeric content and consistent batch widths. Configuration changes require a
new provider and wrapper. A remotely replaced model under an unchanged name
still requires an explicit cache/model-version change and re-embedding.

`Woods::Cache.cache_key` length-prefixes every component, including a single
component, so different argument counts cannot share a response. This component
encoding is unchanged and independent of the retriever's context namespace;
the embedding wrapper uses the new identity above. Custom callers
using single-component keys must clear their affected persistent cache domain
when upgrading, since older unprefixed entries can alias the new encoding;
subsequent calls refill it normally. Namespace clearing still covers both formats.

## Deployment shapes

Woods supports three deployment shapes, pick the preset that matches yours.

| Shape | When | Preset |
|---|---|---|
| **Single-process** | Embed + query in one Ruby VM (dev console, tests, `rails runner` scripts). Simplest. | `:local` |
| **Shared filesystem** | Rake task runs `woods:embed`, separate `woods-mcp` server reads the dump. Common with MCP sidecars. | `:shared_filesystem` |
| **Distributed** | Vectors live in an external service (pgvector / Qdrant) queried by both the embed process and the MCP server. Highest durability, highest ops cost. | `:postgresql` or `:production` |

### Shape 2 setup (`:shared_filesystem`)

```ruby
Woods.configure_with_preset(:shared_filesystem) do |config|
  config.output_dir = Rails.root.join('tmp/woods')
  config.embedding_options = {
    model: 'nomic-embed-text',
    host:  ENV.fetch('OLLAMA_HOST', 'http://localhost:11434') # your own variable; Woods reads none
  }
end
```

The embed run writes `woods.json` + `dumps/<ISO8601>/vectors.bin` + `metadata.msgpack` under `output_dir`. The MCP server reads them at boot, no sqlite3 gem required, no pgvector/Qdrant service needed. Dump retention defaults to the last 3 (configurable via `config.dump_retention_count`).

Requirements:
- `output_dir` must be set and readable by both the embed process and the MCP server.
- The MCP server must know the same `output_dir` (pass via `woods-mcp <DIR>` or set `WOODS_DIR`; see MCP path precedence below).

## Presets

For quick setup, use named presets that configure storage + embedding together:

```ruby
# Local development: no cloud key; requires sqlite3 and a running Ollama service
Woods.configure_with_preset(:local)
# → in_memory vectors, SQLite metadata, in_memory graph, Ollama embeddings

# Shared filesystem: rake embed → separate MCP server reads the dump.
# No sqlite3 gem needed; works on MySQL/Postgres-only hosts.
Woods.configure_with_preset(:shared_filesystem)
# → in_memory everything + Snapshotter-based persistence via output_dir

# PostgreSQL: requires pgvector, sqlite3 gem, OpenAI key, and connection
Woods.configure_with_preset(:postgresql) do |config|
  config.embedding_options = { api_key: ENV.fetch('OPENAI_API_KEY') }
  config.vector_store_options = {
    connection: ActiveRecord::Base.connection
  }
end
# → pgvector vectors, SQLite metadata, in_memory graph, OpenAI embeddings

# Production: requires Qdrant, sqlite3 gem, and OpenAI API key
Woods.configure_with_preset(:production) do |config|
  config.embedding_options = { api_key: ENV.fetch('OPENAI_API_KEY') }
  config.vector_store_options = {
    url: ENV.fetch('QDRANT_URL'),
    collection: ENV.fetch('WOODS_QDRANT_COLLECTION', 'woods'),
    allow_private_hosts: true # only when QDRANT_URL is deliberately private
  }
end
# → Qdrant vectors, SQLite metadata, in_memory graph, OpenAI embeddings
```

Presets can be overridden:

```ruby
Woods.configure_with_preset(:local) do |config|
  config.max_context_tokens = 16000
  config.embedding_model = 'mxbai-embed-large'
end
```

## Pipeline options

| Option | Type | Default | Description |
|--------|------|---------|-------------|
| `precompute_flows` | Boolean or `:best_effort` | `false` | Pre-compute per-action request flow maps during extraction. `true` fails closed: any action whose flow does not assemble aborts the run before publication. `:best_effort` publishes the flows that assemble and records each failure under `flow_failures` in `skipped_files.json` (`entry_point`, `controller`, `action`, `reason: flow_assembly_error`, `error`), leaving the action out of `flows/flow_index.json`. After switching from `:best_effort` back to `true`, run a full extraction: an incremental run refuses to carry recorded failures |
| `extract_navigation_edges` | Boolean | `true` | Extract `link_to`, `redirect_to`, and `form_action` navigation edges from views and controllers |
| `enable_snapshots` | Boolean | `false` | Enable temporal snapshots. Woods automatically migrates its internal output-directory SQLite store; if SQLite is unavailable, it uses the JSON snapshot store. No Rails migration is required. |
| `volatile_dependency_ratio` | Float | `3.0` | A dependency whose commit count (last 365 days) exceeds the dependent's by this ratio appears in the `volatile_dependencies` report (top 20, ranked by PageRank). Must be greater than 1. Report only, never a gate. |
| `volatile_dependency_limit_per_target` | Integer or `nil` | `nil` | Optional maximum report edges per dependency (type and identifier), applied after ranking and before the global top 20. Positive integers only; `nil` leaves the default report unchanged. Distinct relationships consume separate slots. |
| `graph_cycle_limit` | Integer or `nil` | `500` | How many distinct cycles `GraphAnalyzer` enumerates before it stops. Cycle detection finds one cycle per DFS back-edge, so a dense graph has tens of thousands of them and enumerating every one is the largest single cost of the analysis that runs on every extraction. Set to `nil` for exhaustive enumeration. |
| `graph_cycle_max_length` | Integer or `nil` | `50` | The longest cycle recorded, in distinct nodes. A back-edge deep in the DFS closes a cycle as long as the path, which on a large graph is thousands of nodes: unreadable as a report and expensive to canonicalize. Set to `nil` to record a cycle of any length. |
| `method_effects_limit` | Integer or `nil` | `50` | How many public methods one unit records in `metadata.method_effects`. Past the cap the first methods in source order are kept and `method_effects_truncated` is set; the `through` annotation on edges is not capped. Set to `nil` to record every method. The generation fingerprints this value; changing it requires a full extraction before incremental extraction or refresh. |

| `git_recent_commits` | Integer | `5` | How many commit records each unit keeps in `metadata.git.recent_commits`. `commit_count` and `contributors` always cover the whole 365-day window. The generation fingerprints this value; changing it requires a full extraction before incremental extraction or refresh. |
| `git_commit_table_days` | Integer | `365` | How many days before the run's UTC date the commit table (`git_commits.json`, see [Index layout](INDEX_LAYOUT.md#commit-table)) reaches back. |
| `git_commit_table_limit` | Integer | `5000` | The most commits the commit table publishes. The newest are kept; when older commits in the window are dropped the table records `truncated: true`. |
| `git_commit_table_line_stats` | Boolean | `true` | Whether the commit table records each listed file's added and removed lines and hunks. They come from a second `-U0` patch walk over only the table's commits, which costs much more than the table's own walk on a long history; `false` leaves the fields out. |
| `git_commit_table_hunk_budget` | Integer | `50000` | The most hunks the commit table keeps across all commits, newest first (at most 100 per file); files past it keep their line counts and say `hunks_truncated`. |
| `git_commit_table_files_limit` | Integer | `100` | The most files the commit table lists for one commit; the rest are counted in that commit's `files_omitted`. The table's `paths` index is never bounded by it, so co-change stays complete. |
| `incremental_blast_radius_depth` | `:structural`, Integer or `nil` | `:structural` | How far an incremental run walks from a changed file before it stops re-extracting dependents. `:structural` follows inheritance, include and extend edges to any depth and every other edge one hop (#946). `nil` keeps the unbounded transitive closure; an Integer caps the walk at that many hops of any kind. See the note below before changing it. |
| `durable_payload_writes` | Boolean | `false` | Force an `fsync` on every payload file as it is written, on top of the single flush every publish already performs. See the note below before setting it. |
| `parse_cache_source_bytes` | Integer or `nil` | `nil` (1 MB) | How many bytes of source the per-run parse cache keeps syntax trees for. Every analysis that reads a unit's source during a run (`woods:extract`, `woods:incremental`, the self-map) shares one parse per distinct source inside this window; `0` disables the cache. A larger window reuses more but holds more trees and costs GC time, which is why the default is small. |

**Tuning volatile dependency reports.** Start with
`graph_analysis.json`'s `stats.volatile_dependency_count`: it counts every
qualifying edge before either cap, while the array normally keeps only 20.
Raise `volatile_dependency_ratio` until the remaining candidates are useful
for your application. A measured 7k-unit app had 544 qualifying edges at 3.0;
8–10 was a useful ratio there, not a universal recommendation. Commit counts
cover the last 365 days and need complete git history; missing git data is not
proof of stability.

If one hot dependency still fills the list, set
`volatile_dependency_limit_per_target` to a small positive integer such as 3.
Each dependency keeps its highest-ranked edges before the global limit applies,
allowing other dependencies into the report. Different relationship labels
remain separate edges and consume separate slots. With this option enabled,
`stats.volatile_dependencies_limit_per_target` records the setting and
`stats.volatile_dependency_reported_count` counts the final persisted array;
`stats.volatile_dependency_count` still counts all qualifying edges. The extra
stats are absent at the default `nil`. This limits the report, not the work of
finding qualifying edges. Run extraction again after changing either setting;
MCP reads the published report. These findings remain informational, never a
release or architecture gate.

When the JSON snapshot fallback is in use, malformed JSON, invalid snapshot
shapes, and files that cannot be read (including concurrent retention removals)
are warned about and treated as absent. A snapshot needs a hexadecimal string
`git_sha` matching its filename; `extracted_at` may be a string, null, or omitted.
When present and non-null, `units` must be an object whose records are objects.
A malformed record invalidates the entire snapshot, rather than exposing partial
history. Legacy bare identifier keys, omitted/null unit collections, and optional per-unit hash
fields remain supported; timestamp strings are not restricted to a new format.
Unit history limits count matching unit records, not the most recent snapshots
searched (JSON fallback correction included in Woods `2.0.0`). A unit
missing from newer snapshots can still have retained history.
Snapshot lists and unit history omit unusable files; direct lookup returns no
snapshot, and a diff with an unavailable snapshot returns empty added, modified,
and deleted lists. An empty diff in this case is not proof that nothing changed.
New captures compare against the latest usable snapshot. Unusable SHA-named files
still count toward retention and are pruned first when the limit is exceeded;
reading alone does not delete them. Valid legacy snapshots with null or omitted
timestamps are retained ahead of corrupt files, then treated as oldest among
usable snapshots. Direct lookup and diff still reject invalid
caller-supplied SHA paths with an argument error.

`incremental_blast_radius_depth` defaults to `:structural` (#946) because a
unit two hops out really can have content that depends on the changed file,
and in practice that unit is reached along inheritance. An STI grandchild
(`SportsCar < Car < Vehicle`) inherits its grandparent's associations,
validations and callback chain; `:structural` follows inheritance, include and
extend edges to any depth, so it reaches the grandchild, and stops every other
edge after one hop. A nested `has_many :through` is reached too: each through
association publishes a `through_chain` edge to every model on its chain, one
hop away. A missing inheritance edge cannot be followed; set `nil` for the
unbounded closure where that matters, and an Integer only on a tree with no STI
grandchildren. The units a bound stops re-extracting still get their
`dependents` list refreshed, flows within the flow assembler's depth are
reassembled whatever the bound, and
`spec/integration/incremental_equivalence_spec.rb` holds every setting to
full-extraction equivalence.

`durable_payload_writes` is off by default, and off is not the weaker
guarantee. Readers resolve only through `generation.json`, so a payload file
has no reader until that pointer names it. Every publish flushes the whole
payload directory once (`syncfs`, else `sync -f`, else `sync`, else a per-file
`fsync` pass) *before* writing the pointer, which makes the contract: when
`generation.json` is durable, every file in the payload it names is durable.
A crash before that leaves an unreferenced partial payload the next run prunes.

Turning the key on buys exactly one thing: an individual payload file being
durable before the pointer exists. It costs two forced flushes per file, about
8.9ms each on btrfs, so 8000 units is roughly 71s of writing against 1s. It
cannot disable the publish flush, which has no opt-out.

When either cap fires, `graph_analysis.json` reports `stats.cycle_limit_reached: true`
alongside `stats.cycle_count`, so a reader of the `cycles` array can tell a truncated
view from a short one. Enumeration stops at the cap rather than counting past it, so
there is no full population count to publish. Both caps must be a positive Integer or
`nil`; anything else raises `Woods::ConfigurationError`.

## Session tracer options

| Option | Type | Default | Description |
|--------|------|---------|-------------|
| `session_tracer_enabled` | Boolean | `false` | Enable session tracing middleware; set with its store in `config/application.rb` before Railtie initialization |
| `session_tracer_allow_production` | Boolean | `false` | Explicitly allow session tracing in `Rails.env.production?`. Without this opt-in, the Railtie warns and leaves the tracer disabled even when `session_tracer_enabled` is true. Review trace contents, retention, and access controls before enabling it. |
| `session_store` | Object | `nil` | Store backend: `FileStore`, `RedisStore`, or `SolidCacheStore` |
| `session_id_proc` | Proc | `nil` | Custom proc to extract session ID from requests |
| `session_exclude_paths` | Array&lt;String&gt; | `[]` | Path patterns to exclude from tracing |

Configure the complete tracer setup in `config/application.rb`, after Woods is
required and before Rails initialization. A `config/initializers/woods.rb`
assignment is too late to mount this middleware; Woods warns and tracing stays
disabled. Restart the server after changing it.

```ruby
# config/application.rb, after Bundler.require(*Rails.groups)
require 'woods/session_tracer/file_store'

Woods.configure do |config|
  config.session_tracer_enabled = true
  config.session_store = Woods::SessionTracer::FileStore.new(
    base_dir: File.expand_path('../tmp/session_traces', __dir__)
  )
  config.session_exclude_paths = ['/health', '/metrics', '/assets']
end
```

The Rails middleware records traces. Reading them with `session_trace` additionally
requires a custom Index Server process configured with the same store; the
packaged Index executable does not load application initializers. See
[conditional capabilities](MCP_SERVERS.md#conditional-index-capabilities).

### File session retention

`FileStore` accepts `ttl:` in seconds (default `nil`, expiration disabled),
`max_sessions:` (default `1000`), and `max_requests_per_session:` (default `1000`).
TTL expires a file when the store clock reaches its modification time plus the
TTL. Recording after expiry starts a fresh history; expired events are discarded
before appending or migrating legacy filenames, under the same store lock.
When legacy and encoded files coexist, each expires independently before any
surviving histories are merged. Clearing a session is idempotent for supported
IDs, including Unicode and punctuation, and removes both filename formats when
applicable.

### Redis session index compatibility

`RedisStore` lists and clears both legacy SET indexes and recency ZSET indexes.
Listing removes expired members and orders summaries by their last request.
Reads and clears preserve a legacy SET, so upgrading only readers does not
break older writers. Type checks and index operations run atomically in Redis
and tolerate a concurrent writer converting the index.

The first `record` from a newer writer converts the SET to a ZSET atomically.
Upgrade writers together: older SET writers cannot write after that conversion.
Migrated members receive score zero, so they evict in lexical order at the
retention limit until recorded again; new records use their request timestamp.
Session list contents and TTLs are preserved by the index conversion.

### Solid Cache session retention and compatibility

`Woods::SessionTracer::SolidCacheStore` accepts a direct `SolidCache::Store`.
Its coordination layer uses private Solid Cache APIs for uncached, per-key
routing and atomic ownership. Missing APIs raise
`Woods::SessionTracer::SolidCacheCoordination::BackendError`; a gem's version
constraint alone does not establish compatibility. The live contract suite
validates SQLite, PostgreSQL, and MySQL (including MySQL's insert path without
`RETURNING`). See [the version-validation procedure](../CONTRIBUTING.md#solid-cache-session-compatibility)
before upgrading Solid Cache.

Session traces are best-effort diagnostic data. The slot directory and record
rings are bounded by `max_sessions` and `max_requests_per_session`, but the
following crash/eviction limits remain:

- An in-progress admission reserves its directory slot before publishing its
  active-session mapping. Other writers leave that reservation occupied while
  capacity is available. A full directory can evict an unpublished reservation
  to recover an abandoned claim, so capacity pressure can still discard an
  in-flight record. Expired or unpublished owners are preferred for eviction.
- A crashed admission can strand an active-session mapping outside the directory.
  These mappings can accumulate across distinct session IDs, with a bounded
  amount per ID. Recording that session again reclaims its mapping; the normal
  directory bound is not a hard bound on these stranded keys.
- If the backend evicts a slot counter while deep crash-orphan records remain
  in an unoccupied slot, new records can be silently dropped until the counter
  advances past them. This loss is bounded and self-healing, but the affected
  requests are not recovered.
- Losing the epoch key fences every live session. Old traces become unreadable,
  and each session is admitted again on its next record. This deliberately
  favors privacy over retention so previously cleared data stays cleared.

Do not use this store as an audit log or the only record of a request.

## Gem indexing

`config.add_gem` is accepted for forward compatibility but **not implemented**: nothing in the
extraction path reads the registered gem configs, and calling it emits a warning.
`RailsSourceExtractor` indexes a fixed set of Rails framework paths only.

Priority levels (`:low`, `:medium`, `:high`) affect retrieval ranking when framework source is relevant to a query.

## Extractors

`config.extractors` is **deprecated** and has no effect. All 42 extractors
always run during a full extraction, regardless of what this array holds.
Nothing in the extraction path reads it (`Woods::Extractor::EXTRACTORS` is a
frozen constant, not derived from config). Full, incremental, refresh and watch
runs cover the same extractors whatever the option holds.

- Reading and assigning it keep working until it is removed in Woods 3.0.
- An explicit assignment, default list included, prints one deprecation
  warning per process. Woods' own defaults and a normal boot never do.
- Remove the line from your initializer. Nothing replaces it, and there is no
  plan for extractor selection.

```ruby
config.extractors = %i[models controllers services]
# => [woods] DEPRECATED: config.extractors is deprecated and has no effect: every
#    extractor always runs. Remove the assignment from your Woods initializer;
#    the option will be removed in Woods 3.0.
```

The full list of what always runs:

| Symbol | Extractor | What it adds |
|--------|-----------|-------------|
| `:models` | ModelExtractor | ActiveRecord models, with concerns inlined and schema prepended |
| `:controllers` | ControllerExtractor | Controllers with route context and filter chains |
| `:services` | ServiceExtractor | Service/interactor/operation objects |
| `:components` | PhlexExtractor | Phlex components |
| `:view_components` | ViewComponentExtractor | ViewComponent classes |
| `:jobs` | JobExtractor | ActiveJob/Sidekiq workers |
| `:mailers` | MailerExtractor | ActionMailer classes |
| `:graphql` | GraphQLExtractor | GraphQL types, mutations, resolvers, queries |
| `:serializers` | SerializerExtractor | AMS/Blueprinter/Alba/Draper serializers |
| `:managers` | ManagerExtractor | SimpleDelegator wrapper classes |
| `:policies` | PolicyExtractor | Non-Pundit domain policy classes |
| `:validators` | ValidatorExtractor | Custom ActiveModel validators |
| `:concerns` | ConcernExtractor | ActiveSupport::Concern modules |
| `:routes` | RouteExtractor | Rails routes |
| `:middleware` | MiddlewareExtractor | Rack middleware stack |
| `:i18n` | I18nExtractor | Locale translation files |
| `:pundit_policies` | PunditExtractor | Pundit authorization policies |
| `:configurations` | ConfigurationExtractor | Rails initializers + behavioral profile |
| `:engines` | EngineExtractor | Mounted Rails engines |
| `:view_templates` | ViewTemplateExtractor | ERB view templates |
| `:migrations` | MigrationExtractor | ActiveRecord migrations |
| `:action_cable_channels` | ActionCableExtractor | ActionCable channels |
| `:scheduled_jobs` | ScheduledJobExtractor | Recurring/scheduled jobs |
| `:rake_tasks` | RakeTaskExtractor | Rake task definitions |
| `:state_machines` | StateMachineExtractor | AASM/Statesman state machines |
| `:events` | EventExtractor | Event publish/subscribe patterns |
| `:decorators` | DecoratorExtractor | Decorators, presenters, form objects |
| `:database_views` | DatabaseViewExtractor | SQL views (Scenic) |
| `:database_tables` | DatabaseTableExtractor | Tables in the live schema, including tables no model owns |
| `:external_consumers` | ExternalConsumerExtractor | Declared external readers of shared tables |
| `:js_modules` | JsModuleExtractor | JavaScript/TypeScript modules (shallow; Stimulus, Alpine, Stencil names) |
| `:caching` | CachingExtractor | Cache usage patterns |
| `:factories` | FactoryExtractor | FactoryBot factory definitions |
| `:test_mappings` | TestMappingExtractor | Test file → subject, test support, and route coverage |
| `:test_support` | TestSupportExtractor | Helper modules, shared examples/contexts, matchers, suite configuration |
| `:rails_source` | RailsSourceExtractor | Rails/gem framework source (toggle via `include_framework_sources`) |
| `:poros` | PoroExtractor | Plain Ruby objects in app/models, plus unclaimed Ruby under app/ (`unclaimed_ruby_paths`) |
| `:graphql_operations` | GraphQLOperationExtractor | Client GraphQL operation documents (needs the graphql gem loaded) |
| `:libs` | LibExtractor | Ruby files in lib/ |
| `:config_files` | ConfigFileExtractor | YAML configuration and data files (key structure only) |
| `:docs` | DocExtractor | Markdown documentation (`documentation_paths`) |

See [EXTRACTOR_REFERENCE.md](EXTRACTOR_REFERENCE.md) for what each one captures in detail.

### Component directories

| Option | Type | Default | Description |
|--------|------|---------|-------------|
| `component_paths` | Array&lt;String&gt; | `["app/components", "app/views/components", "app/views"]` | Directories `PhlexExtractor` and `ViewComponentExtractor` walk before reading `descendants`, relative to `Rails.root`. |

Both component extractors discover their units from
`component_base.descendants`, which only knows classes something has already
loaded. Rails leaves `app/views` out of both `autoload_paths` and
`eager_load_paths`, so an app that keeps components beside their templates and
opts that subtree into autoloading has components that resolve by name and are
absent from `descendants` for the whole extraction. Woods asks the autoloader
for each file under these directories first.

```ruby
Woods.configure do |config|
  # Components live under app/ui/ in this app, nowhere else.
  config.component_paths = %w[app/ui]
end
```

`nil` means the defaults above. An explicitly empty array means walk nothing,
which is how an app that keeps no components (or eager-loads all of them) opts
out of the walk entirely:

```ruby
Woods.configure { |config| config.component_paths = [] }
```

Nested entries collapse into their ancestor, so the default list walks
`app/components` and `app/views` and never hands a file under
`app/views/components` to the autoloader twice.

The constant expected of a file comes from the owning Zeitwerk loader
(`cpath_expected_at`), so the app's inflections (`api_card` => `APICard`),
collapsed directories and namespaces are honoured; a plain `camelize` of the
relative path is the fallback for a loader that predates that API. Included in
Woods `2.1.1`: earlier releases camelized only, and a component whose expected
name was wrong was never loaded and silently missing from both families. A
file whose expected constant resolves to nothing is counted as unresolved and
logged at debug level with the constant that was expected.

A file is loaded only when a Rails autoload path owns it, so the constant its
path implies is the one Zeitwerk manages. A directory that is not autoloaded is
walked and skipped; one `Rails.logger.debug` line per extraction says how many
files that was, so the misconfiguration is visible instead of looking like an
app with no components.

### External table consumers

| Option | Type | Default | Description |
|--------|------|---------|-------------|
| `external_table_consumers` | Hash&lt;String, Array&lt;String&gt; or Hash&gt; | `{}` | Other applications that read or write this database, as consumer name => table names read, or `{ reads: [...], writes: [...] }`. Each becomes an `external_consumer` unit with `reads_table` and `writes_table` edges to the table units. |
| `external_table_consumers_path` | String, nil | `nil` | A YAML file of the same shape, relative to `Rails.root`, merged with the setting above. |

```ruby
Woods.configure do |config|
  config.external_table_consumers = {
    "storefront" => %w[products orders],                          # reads only
    "public-site" => { reads: %w[products], writes: %w[carts] }
  }
  config.external_table_consumers_path = "config/woods/external_consumers.yml"
end
```

```yaml
# config/woods/external_consumers.yml
storefront:
  - products
  - orders
public-site:
  reads:
    - products
  writes:
    - carts
```

An Array is shorthand for `reads`. A table both read and written gets one
edge per role.

Both settings are validated at assignment and raise
`Woods::ConfigurationError` on anything but plain data. Procs are refused.
A consumer named in both places reads the union of its tables.

**Prefer the file when the list changes.** An incremental run re-runs the
consumers when the declared file changes. A change to
`external_table_consumers` itself is an initializer change, which needs a
full extraction.

### Event patterns

| Option | Type | Default | Description |
|--------|------|---------|-------------|
| `event_patterns` | Array&lt;Hash&gt; | `[]` | Extra publish/subscribe call shapes `EventExtractor` recognizes, on top of its built-in `ActiveSupport::Notifications` and Wisper patterns. |
| `event_paths` | Array&lt;String&gt; | `%w[app]` | Directories, relative to `Rails.root`, whose `**/*.rb` files `EventExtractor` scans for built-in and configured patterns. |

`EventExtractor` knows two event systems out of the box. An application that
wraps its events in its own class needs to describe that wrapper:

```ruby
Woods.configure do |config|
  config.event_patterns = [
    { role: :publisher,  pattern: /Ledger\.emit\s*\(\s*:?["']?([\w.:-]+)/, system: :ledger },
    { role: :subscriber, pattern: /Ledger\.on\s*\(\s*:?["']?([\w.:-]+)/,   system: :ledger }
  ]
end
```

- **`role`**: `:publisher` or `:subscriber`.
- **`pattern`**: a `Regexp`. Its first capture group is the event name. The
  example accepts both `Ledger.emit(:checkout_completed)` and
  `Ledger.emit("checkout.completed")`. A match whose first group did not
  participate is skipped. A pattern with named groups must name the event
  with `(?<name>...)`: Ruby makes unnamed groups non-capturing once any group
  is named. It may also capture `(?<scope>...)`.
- **`system`**: a `Symbol` label for the event system.

Configured patterns scan every `.rb` file under the `event_paths` roots after
the built-in ones.

The setter validates each entry when it is assigned. A role outside
`:publisher`/`:subscriber`, a pattern that is not a `Regexp` or has no capture
group, a pattern with named groups but no `(?<name>...)`, or a `system` that is
not a `Symbol` raises `Woods::ConfigurationError`.
The previous value is kept.

**You own your pattern's complexity.** Woods runs each pattern over every
scanned file as written. Avoid shapes that backtrack polynomially: an
unanchored quantified run followed by something that can fail, or adjacent
quantifiers that match the same characters (`\s*\(?\s*`). On Ruby 3.2+ each
configured pattern carries a 1-second per-match limit. A pattern that exceeds
it is logged, contributes nothing for that file, and the other patterns still
run. Older Rubies have no engine-level limit, so a catastrophic pattern there
stalls extraction.

**The system label is metadata, not identity.** An event unit's identifier is
the event name alone, so existing identifiers never change. When patterns are
configured, every event unit also carries `metadata.systems`: each system that
used the name, in the order first seen. `metadata.pattern` stays the first of
them. Two systems emitting the same name produce one unit listing both.

**Scope and sub-event detail is metadata too.** Configured matches also fill
two lists, each in first-seen order without duplicates:

| Key | Filled from |
|-----|-------------|
| `metadata.scopes` | the `(?<scope>...)` capture, and a `scope:` string or symbol literal passed to the matched call |
| `metadata.sub_events` | an `event:` string or symbol literal passed to the matched call |

Literals are read from the matched call's parse tree, one level deep:

- its own keyword arguments: `emit(:x, scope: "a")`
- a hash-literal argument: `emit(:x, { **details, scope: "a" })`
- the hash arguments of a `merge`, `merge!`, `reverse_merge` or `deep_merge`
  argument: `emit(:x, details.merge(scope: "a"))`

A `scope:` nested deeper (`merge(meta: { scope: "a" })`), passed to any other
call, or computed (`event: ok ? "a" : "b"`) is not recorded. For example,
`Ledger.emit(:checkout_completed, scope: "receipts", event: "receipt_printed")`
records `scopes: ["receipts"]` and `sub_events: ["receipt_printed"]` on the
`checkout_completed` unit.

With `event_patterns` unset or empty, event units are byte-identical to an
extraction without the option. No `systems`, `scopes` or `sub_events` key is
written.

**Changing `event_patterns` needs a full extraction.** The configuration is not
part of any incremental fingerprint. `woods:incremental` re-runs `EventExtractor`
only when a `.rb` file under an `event_paths` root changes, and then with the
new patterns, so
units for files that did not change can stay stale until `woods:extract` runs.

**`event_paths` chooses the scan roots.** The default, `%w[app]`, is the only
root scanned before the option existed. An application whose event wrapper or
listeners live in `lib/` adds it:

```ruby
Woods.configure do |config|
  config.event_paths = %w[app lib]
end
```

The setter requires a non-empty `Array` of non-empty `String`s, each relative
to `Rails.root` without `..` segments. It drops empty and `.` segments, so
`./lib/` and `lib//` both name `lib` and `.` names the root itself. Anything
else raises `Woods::ConfigurationError` and keeps the previous value. A root
that does not exist is skipped.

**Edits under every configured root are incremental.** `woods:incremental`
re-runs `EventExtractor` wholesale when any `.rb` file under an `event_paths`
root changes, so with `%w[app lib]` a publisher added to or removed from a
`lib/` file is picked up without a full extraction.

**The plugin hook and the watch daemon see `app/` and `lib/` roots only.**
The hook predicate,
`plugin/hooks/woods-input-rules.sh`, is generated from the default rules, not
from your configuration, so it treats a `.rb` edit under another `event_paths`
root (`engines/ledger`, say) as ignorable. Declare such a root with
`woods-extract --source-root PATH`: the hook reads declared roots from the
published manifest and treats a Ruby edit under one as incremental input. The
watch daemon reloads only `app/`, `lib/` and declared roots, so it needs the
same declaration. A direct `woods:incremental` run does not.

**Changing the `event_paths` value itself needs one full extraction.** Events
already indexed were scanned under the old roots and stay as they are until an
`event_paths` file changes or `woods:extract` runs.

### Unclaimed Ruby paths

| Option | Type | Default | Description |
|--------|------|---------|-------------|
| `unclaimed_ruby_paths` | Array&lt;String&gt; | `["app/**/*.rb"]` | Globs, relative to `Rails.root`, that `PoroExtractor` sweeps for Ruby no file-based extractor owns. |

Without the sweep, a file under `app/` became a unit only when a dedicated
extractor claimed its directory. Helpers, view models, routing constraints, an
app-local `app/lib`, and non-component Ruby beside components produced nothing.

A path is swept when all of these hold:

- it matches one of the globs and ends in `.rb`;
- it is not under `app/assets/` or `app/javascript/`;
- no file rule in `PathDispatcher` owns it. The PORO scan, the runtime
  model-mixin guard, and the cache-usage scan do not count as owners.

Directories of class-discovered extractors (controllers, mailers, channels,
components) have no file rule, so they are swept too. A class whose ancestry
belongs to one of those extractors (or to a job, serializer, or GraphQL base) is
never emitted by the sweep, so typed units are not duplicated. Its plain
neighbours are. Outside `app/models`, a class unit also needs its canonical
declaration in that file.

An owned path under the globs whose owning extractors emit no unit for it falls
back to the same PORO path, marked `metadata.discovered_via: "owner_fallback"`.

Swept units are `poro` units with `metadata.discovered_via: "unclaimed_sweep"`.
`app/models` is always scanned and its units carry no marker.

```ruby
Woods.configure do |config|
  config.unclaimed_ruby_paths = %w[app/helpers/**/*.rb app/view_models/**/*.rb]
end
```

Use `[]` to keep the PORO extractor on `app/models` only. The setter rejects a
value that is not an Array and any entry that is not a non-empty, relative glob
without `..`, raising `Woods::ConfigurationError` and keeping the previous value.

A glob can also name template files (`config/**/*.erb`). Templates are never
swept as Ruby. Each ERB, HAML, Jbuilder, or Slim file a glob matches that no
unit covers is listed in `skipped_files.json`: `non_view_template` outside the
view directories (a crontab template), `unsupported_template_engine` or
`rejected_by:view_templates` inside them. A template beside the Ruby file of a
unit, such as a component sidecar, counts as covered.

**Changing `unclaimed_ruby_paths` needs a full extraction.** The value is not
part of any incremental fingerprint. Incremental runs dispatch with the current
globs, so a file outside the changed set keeps its old classification until
`woods:extract` runs.

### GraphQL document paths

| Option | Type | Default | Description |
|--------|------|---------|-------------|
| `graphql_document_paths` | Array&lt;String&gt; | `["app/javascript/**/*.{graphql,gql}", "app/frontend/**/*.{graphql,gql}"]` | Globs, relative to `Rails.root`, that `GraphQLOperationExtractor` scans for client operation documents. |

```ruby
Woods.configure do |config|
  config.graphql_document_paths = ['app/javascript/**/*.graphql', 'client/**/*.{graphql,gql}']
end
```

Use `[]` to turn the family off. A path under `node_modules` never matches. The
setter rejects a value that is not an Array and any entry that is not a
non-empty, relative glob without `..`, raising `Woods::ConfigurationError` and
keeping the previous value.

The same globs decide what an incremental run and the watch daemon treat as a
document change. The generated plugin hook predicate has no Ruby and uses the
default roots.

**Changing `graphql_document_paths` needs a full extraction.** The value is not
part of any incremental fingerprint.

### Configuration files

| Option | Type | Default | Description |
|--------|------|---------|-------------|
| `config_file_paths` | Array&lt;String&gt; | `["config/*.yml", "config/**/*.yml", "app/data/**/*.yml"]` | Globs, relative to `Rails.root`, that `ConfigFileExtractor` indexes as `config_file` units. |
| `config_file_values` | Boolean | `false` | Store leaf values next to key paths. Credential-named keys, credential-shaped values and ERB stay redacted. |
| `settings_readers` | Array&lt;Hash&gt; | `[]` | Settings constants built from a YAML file. A read through one adds a `reads_config` edge to that file. |

```ruby
Woods.configure do |config|
  config.config_file_paths = %w[config/*.yml config/settings/**/*.yml app/data/**/*.yml]
  config.settings_readers = [{ constant: 'Settings', file: 'config/settings.yml' }]
end
```

Only `.yml` and `.yaml` matches are read, and `config/locales` stays with the
i18n extractor. Secret-bearing files are never opened, whatever the globs say:
a basename containing `credential`, `secret`, `password`, `passwd`, `token`,
`private_key`, `api_key`, `apikey` or `keystore`, a `.enc` or `.key` file, and
anything under `config/credentials/`. See
[ConfigFileExtractor](EXTRACTOR_REFERENCE.md#configfileextractor) for what a
unit holds.

A `settings_readers` entry names a `constant` (`"Settings"`,
`"Billing::Limits"`) and a root-relative `file`. `Settings.payments.api_host`
and `Settings[:payments]` then link the reading unit to the file. A namespaced
constant that only ends in the name (`Widget::Settings`) does not match.

Each setter validates its value, raises `Woods::ConfigurationError` on a
malformed one and keeps the previous value.

**Changing any of the three needs a full extraction.** The values are not part
of any incremental fingerprint.

### Test support paths

| Option | Type | Default | Description |
|--------|------|---------|-------------|
| `test_support_paths` | Array&lt;String&gt; | `["spec/support/**/*.rb", "spec/*_helper.rb", "spec/lib/**/*.rb", "test/support/**/*.rb", "test/*_helper.rb", "test/lib/**/*.rb"]` | Globs, relative to `Rails.root`, whose Ruby files `TestSupportExtractor` indexes as `test_support` units. |

Files the test mapping extractor claims (`spec/**/*_spec.rb`, `test/**/*_test.rb`)
are never test support, whatever the globs match. Glob syntax is the same as
`unclaimed_ruby_paths`.

```ruby
Woods.configure do |config|
  config.test_support_paths += ['features/support/**/*.rb']
end
```

The setter rejects a value that is not an Array and any entry that is not a
non-empty, relative glob without `..`, raising `Woods::ConfigurationError` and
keeping the previous value.

**Changing `test_support_paths` needs a full extraction.** The value is not
part of any incremental fingerprint. The hook predicate knows only the default
locations, so an edit under an added root outside `spec/` and `test/` is picked
up by `woods:incremental` and the watch daemon, not by the editor hook.

### Test subdomain helpers

| Option | Type | Default | Description |
|--------|------|---------|-------------|
| `test_subdomain_helpers` | Array&lt;String&gt; | `["with_subdomain", "use_subdomain", "using_subdomain", "set_subdomain", "switch_to_subdomain", "on_subdomain"]` | Test helper methods whose literal argument names the subdomain a test's requests use. |

A literal path in a feature, system or request test is matched against
subdomain-constrained routes using the one subdomain its file names, read from
`host!`, `Capybara.app_host`, a `subdomain:` option, or a call to one of these
helpers: `with_subdomain("shop") { visit "/settings" }`.

```ruby
Woods.configure do |config|
  config.test_subdomain_helpers += ['on_storefront']
end
```

Each entry must be a method name; anything else raises
`Woods::ConfigurationError` and keeps the previous value.

### Source-reference callers

| Option | Type | Default | Description |
|--------|------|---------|-------------|
| `source_reference_callers` | Hash | every constant-owned type, see below | Which unit types publish verified `code_reference` edges from the [constant-reference pass](EXTRACTOR_REFERENCE.md#constant-source-references), and which target types each may reference. |

The Hash names only the caller types to change. Every other type keeps its
default. A value is one of:

- `:all`: the caller may reference every constant-owned unit type.
- an Array of target types: the caller may reference only those.
- `false` (or `[]`): the type is not a caller. Its references are still parsed
  and cached, and it stays a valid target.

Defaults:

| Caller types | Target types |
|--------------|--------------|
| `model`, `controller`, `service`, `poro`, `lib`, `concern`, `job`, `mailer`, `component`, `view_component`, `serializer`, `decorator`, `validator`, `policy`, `pundit_policy`, `manager`, `action_cable_channel` | all |
| `graphql_type`, `graphql_mutation`, `graphql_resolver`, `graphql_query` | all except the four GraphQL types |

GraphQL units skip their own family because `type_reference` and
`field_resolver` edges already state those relationships.

Components reference components (LOS-123). A component that a caller renders
or declares as a slot already has a `render` or `slot` edge, and the pass adds
no `code_reference` beside it, from any caller type. A component the caller
only constructs and passes on (`Wrapper.new(primary: Kit::Button.new)`),
compares with `is_a?` or hands over as a constant gains the `code_reference`
edge. Every occurrence stays a `metadata.references` span either way. Before
this default, those callers had no edge at all; indexes written under the
earlier default need one full extraction (see below).

```ruby
Woods.configure do |config|
  config.source_reference_callers = {
    component: %i[model service poro job mailer], # narrow component callers
    serializer: false,                             # serializers publish no reference edges
    graphql_type: :all                             # include GraphQL-to-GraphQL references
  }
end
```

The policy filters edges that were already verified against the loaded
application. It cannot add an unverified edge. The setter raises
`Woods::ConfigurationError` for an unknown type and keeps the previous value.

**Edge growth.** Each caller type adds one edge per distinct verified target it
names. On the test application scaled to 1,200 components with 9
non-component references each, component callers added 10,799 edges (2,414 to
13,213 in total). Larger dependency sets can widen the incremental blast radius.

**Changing `source_reference_callers` needs a full extraction.** The policy is
recorded in `source_references.json`. Incremental extraction and
`woods:refresh` stop with a full-extraction diagnostic when the recorded policy
differs from the configured one, and the previous generation stays active.

### Rake task paths

| Option | Type | Default | Description |
|--------|------|---------|-------------|
| `rake_task_paths` | Array&lt;String&gt; | `["lib/tasks/**/*.rake", "rake/**/*.rake", "Rakefile"]` | Files, relative to `Rails.root`, that `RakeTaskExtractor` reads for task definitions. |

Each entry has one of three shapes:

- `dir/**/*.ext`: every matching file under `dir`;
- `dir/*.ext`: matching files directly inside `dir`;
- `path/to/File`: one file.

Ruby files under a listed directory are indexed as the tasks' support code
(`metadata.kind: "rake_support"`), unless another extractor owns them. A
missing directory or file is skipped.

```ruby
Woods.configure do |config|
  config.rake_task_paths = ['lib/tasks/**/*.rake', 'ops/*.rake', 'Rakefile']
end
```

The setter rejects a value that is not an Array and any entry outside the three
shapes (absolute, containing `..`, or using another glob form), raising
`Woods::ConfigurationError` and keeping the previous value. The narrow grammar
is what lets the same entries drive incremental dispatch, the watch daemon and
the plugin's change predicate.

**Changing `rake_task_paths` needs a full extraction.** Incremental runs
dispatch with the current entries, and tasks indexed under the old ones stay
until a rake file changes or `woods:extract` runs. The plugin's shell predicate
is generated from the defaults; a custom directory is still picked up by
`woods:incremental` and the watch daemon.

### JavaScript paths

| Option | Type | Default | Description |
|--------|------|---------|-------------|
| `javascript_paths` | Array&lt;String&gt; | `["app/javascript/**/*.{js,ts,jsx,tsx,mjs}", "app/assets/javascripts/**/*.js"]` | Globs, relative to `Rails.root`, that `JsModuleExtractor` scans for `js_module` units. |

Each matching `.js`, `.ts`, `.jsx`, `.tsx` or `.mjs` file becomes one unit
identified by its root-relative path. Whatever a glob reaches, files under a
`node_modules/`, `vendor/`, `public/`, `dist/`, `build/`, `builds/`, `tmp/` or
`coverage/` directory, minified bundles (`*.min.js`) and TypeScript declaration
files (`*.d.ts`) are never indexed.

JavaScript tests are skipped too, unless a glob names them: a file whose name
contains `.test.` or `.spec.`, and anything under a `__tests__/`,
`__mocks__/`, `spec/` or `test/` directory. A glob that itself contains one of
those markers reaches them, so
`config.javascript_paths += ['app/javascript/**/*.test.ts']` indexes the
TypeScript tests and nothing else from that set. The literal prefix of each glob (its
directories before the first wildcard) is also where bare import specifiers
such as `controllers/clipboard_controller` and `@/shared/format` resolve.

```ruby
Woods.configure do |config|
  config.javascript_paths = %w[app/javascript/**/*.{js,ts} frontend/src/**/*.{ts,tsx}]
end
```

Use `[]` to disable the unit type. The setter rejects a value that is not an
Array and any entry that is not a non-empty, relative glob without `..`,
raising `Woods::ConfigurationError` and keeping the previous value.

The same predicate (`Woods::JavascriptPaths.source?`) decides which changed
paths re-run the extractor incrementally and which the watch daemon classifies
as `:reextract`. **Changing `javascript_paths` itself needs a full
extraction**: the value is part of the generation's configuration fingerprint,
so incremental extraction and `woods:refresh` refuse with
`Woods::ExtractionConfigChanged` until `woods:extract` runs.

### Dependents headline

| Option | Type | Default | Description |
|--------|------|---------|-------------|
| `reverse_includes_tests` | Boolean | `false` | Whether the `dependents` headline counts mapped tests (`test_mapping` units reached through `test_coverage`) beside code. |

Mapped tests are listed either way; the setting changes only
`dependent_counts.headline`. The Index Server reads it per query, extraction
never reads it, and it is not part of the configuration fingerprint, so
changing it needs no re-extraction. An MCP server started without the host
initializer takes it from `WOODS_REVERSE_INCLUDES_TESTS` (`1`/`true`/`yes`/`on`
or `0`/`false`/`no`/`off`), which wins over the configuration value. Any
other value is ignored with a warning on stderr, and the configuration value
applies.
`woods_status` reports the value in use as `features.reverse_includes_tests`.
See [dependents families](MCP_SERVERS.md#dependents-families-and-headline).

### Documentation paths

| Option | Type | Default | Description |
|--------|------|---------|-------------|
| `documentation_paths` | Array&lt;String&gt; | `README.md`, `docs/**/*.md`, `doc/**/*.md`, `CLAUDE.md`, `AGENTS.md`, `.claude/rules/**/*.md`, `.claude/skills/**/*.md`, `.github/**/*.md` | Globs, relative to `Rails.root`, that `DocExtractor` indexes as `doc` units. |
| `documentation_exclude` | Array&lt;String&gt; | `**/CHANGELOG*.md`, `**/node_modules/**/*`, `**/vendor/**/*`, `doc/api/**/*`, `docs/api/**/*` | Globs removed from `documentation_paths`. |
| `retrieve_documentation` | Boolean | `true` | Whether retrieval returns `doc` units when the caller gives no `types:` filter. |

```ruby
Woods.configure do |config|
  config.documentation_paths += ['handbook/**/*.md']
  config.documentation_exclude += ['docs/archive/**/*']
  config.retrieve_documentation = false
end
```

Use `documentation_paths = []` to index no documentation. Both setters reject a
value that is not an Array and any entry that is not a non-empty, relative glob
without `..`, raising `Woods::ConfigurationError` and keeping the previous value.

Hidden directories are not read, with three exceptions: `.claude/rules`,
`.claude/skills` and `.github`. Source capture and the watch daemon walk those
three and no other dot directory, so `documentation_paths` refuses a glob under
any other one. Directories the watcher ignores (`node_modules`, `tmp`, `log`,
`coverage`, `vendor/bundle`) are never indexed either.

With `retrieve_documentation = false`, `doc` units are excluded from retrieval
by default, like `test_mapping` units, and a caller reaches them with
`types: ["doc"]`. An MCP server started without the host initializer takes the
same switch from `WOODS_RETRIEVE_DOCUMENTATION=0`, which wins over the
configuration value.

**Changing `documentation_paths` or `documentation_exclude` needs a full
extraction**: both are part of the generation's configuration fingerprint, so
incremental extraction and `woods:refresh` refuse with
`Woods::ExtractionConfigChanged` until `woods:extract` runs.
`retrieve_documentation` is not: it changes what retrieval returns, not what is
extracted. The plugin's change hook and a process that has not loaded Woods'
extractors recognize the default roots only; the watch daemon and the rake
tasks use the configured ones.

## Console MCP options

These options configure the Console MCP server (live database queries via
MCP). See [CONSOLE_MCP_SETUP.md](CONSOLE_MCP_SETUP.md) for the full
deployment guide including defense layers.

The Console MCP server is deprecated and will be removed in Woods 3.0, together with these options.
They keep working through 2.x; a new setup should leave `console_mcp_enabled` off.

| Key | Type | Default | Description |
|---|---|---|---|
| `console_mcp_enabled` | Boolean | `false` | Master switch. When `false`, stdio exits and the mounted Console middleware passes requests through to Rails. Setting it prints nothing; each Console start prints one deprecation line. |
| `console_mcp_http_enabled` | Boolean | `true` | HTTP transport switch; effective only while the master switch is on. Set `false` for stdio-only use without HTTP token validation or an active HTTP endpoint. Read at request time. |
| `console_mcp_token` | String | `ENV['WOODS_CONSOLE_MCP_TOKEN']` or `nil` | Bearer token required on every enabled Console HTTP request. With both Console flags enabled, production boot raises on a missing token; other environments warn and requests fail closed with 401. A configured token shorter than 32 characters raises at boot while HTTP is enabled. Explicit stdio-only configurations skip HTTP token validation. Generate with `SecureRandom.hex(32)`. |
| `console_mcp_allowed_origins` | Array\<String\> | `%w[http://localhost http://127.0.0.1 http://[::1]]` | Shared guard/SDK allowlist (included in Woods 2.1). Exact cross-origin entries include the port; portless entries also permit same-authority traffic. Include the actual browser origin and non-loopback endpoint authority. Restart after changes. |
| `console_mcp_path` | String | `/mcp/console` | URL path captured when Rack middleware mounts. Set a custom path in `config/application.rb` before Railtie initialization, then restart. |
| `console_embedded_read_tools` | Boolean | `false` | Register `console_sql` and `console_query` in supported stdio and Rack modes. |
| `console_sql_default_limit` | Integer | `100` | Rows `console_sql` returns when the caller passes no `limit`. |
| `console_sql_max_limit` | Integer | `1000` | Ceiling applied to a requested `console_sql` `limit`. The tool schema still rejects a `limit` above 10000. |
| `console_blocked_tables` | Array\<String\> | `Woods::DEFAULT_CONSOLE_BLOCKED_TABLES` | TableGate denylist (case-insensitive). Bare names match every schema; qualified names (`schema.table`) match exactly. |
| `console_redacted_columns` | Array\<String\> | `Woods::DEFAULT_CONSOLE_REDACTED_COLUMNS` | Column names whose values are replaced with `[REDACTED]` in responses, and which are refused as aggregate, scope, find, and order inputs. |
| `console_redacted_key_values` | Array\<Hash\> | `[]` | EAV-style redaction patterns. Each entry: `{ key_column:, value_column:, sensitive_keys: [] }`. |
| `console_credential_defense_enabled` | Boolean | `true` | Layer 5 toggle for the CredentialScanner. Leave on unless you have a specific reason to disable. |
| `console_credential_rotation_warning` | Boolean | `true` | Emit a structured log warning when any Rails credentials file is modified after process start. |
| `console_unsafe_eval_enabled` | Boolean | `nil` | Legacy setting. `console_eval` is unavailable; enabling it fails closed at server construction. |
| `console_unsafe_eval_confirmation` | `Confirmation` | `nil` | Legacy option retained for compatibility; passing it fails closed. |
| `console_unsafe_eval_audit_log_path` | String/Pathname | `nil` | Legacy option retained for compatibility; passing it fails closed. |

## Notion export

| Key | Type | Default | Description |
|---|---|---|---|
| `notion_export_column_defaults` | Boolean | `false` | Send raw column default values to the Notion Columns database. Off by default: Notion receives `Has default` only. Values sent under the opt-in are credential-scanned and any match is redacted. |

## Environment variables

These variables are read by the gem and its MCP servers at runtime. They complement (not replace) the configure block, most exist so the MCP servers, rake tasks, and exporters can self-configure or override config without an initializer edit.

### Index server (`woods-mcp` / `woods-mcp-http` / `woods-mcp-start`)

| Variable | Default | Purpose |
|----------|---------|---------|
| `WOODS_RETRIEVAL_MODE` | `semantic` | Explicit packaged MCP retrieval mode: `semantic` or `lexical`. Lexical reads extraction unit JSON without provider autodetection, credentials or vector artifacts. |
| `WOODS_DIR` | unset | MCP extraction-index path, after a positional argument and before `WOODS_OUTPUT`. See precedence below. |
| `WOODS_OUTPUT` | unset | MCP index-path fallback when neither a positional path nor `WOODS_DIR` is set; included in Woods `2.0.0`. |
| `WOODS_REQUIRE_INDEX` | unset | Set to `"1"` to fail closed: the server refuses to boot (raises `MissingArtifact`) unless a real index (`woods.json`) is present, a static source map (`woods:self_map`) included. By default an extract-only host boots in pattern/structural mode without it and `woods_status` reports `bootstrap.status: not_configured` with a reason. Explicit lexical mode requires a valid published extraction index, not `woods.json`. |
| `WOODS_SOURCE_ROOT` | unset | Included in Woods 2.2. The source root the MCP reader's `woods_status` source freshness check reads, over both the recorded root and the root it re-resolves from the served index location. Use it when the index's checkout is served at another path and no application root owns the index directory. Reported as `root_source: explicit`. See [a checkout served under another path](SOURCE_FRESHNESS.md#a-checkout-served-under-another-path). |
| `WOODS_MCP_ALLOW_MISMATCH` | unset | Set to `"1"` (or `true`/`yes`) to let `woods-mcp-start` serve an index another checkout of the repository recorded; equivalent to `--allow-mismatch`. Without it the launcher exits naming both checkouts. Branch differences only warn when both paths resolve to the same checkout; an unresolved-root `--client-identity` comparison refuses on a branch difference (`client_identity_differs`). See [served index identity](MCP_SERVERS.md#served-index-identity). |
| `WOODS_MCP_CHECKOUT` | unset | Set to `"1"` (or `true`/`yes`) for `woods-mcp-start --checkout`: serve `tmp/woods` (or `WOODS_OUTPUT`, resolved against the checkout) in the checkout containing the working directory, with no index path. An index path or `WOODS_DIR` as well is a usage error. See [launch for the current checkout](MCP_SERVERS.md#launch-for-the-current-checkout---checkout). |
| `WOODS_MCP_AWAIT_INDEX` | unset | Set to `"1"` (or `true`/`yes`) for `--await-index` on `woods-mcp-start` or `woods-mcp` (which then needs an index path: an argument, `WOODS_DIR` or `WOODS_OUTPUT`): a directory with no published index, or none at all, is not an error; the server starts, every tool but `woods_status` answers a retryable `building` result, and the first published generation is served with no restart. Every generation it serves is checked against the client's checkout, as a strict launch checks the index; `woods_status.restart_recommended` lists what only a restart adds. Not read by `woods-mcp-http`. See [starting before the index exists](MCP_SERVERS.md#starting-before-the-index-exists---await-index). |
| `WOODS_MCP_CLIENT_ROOT` | unset | Absolute path of the directory the client session runs in, as the client sees it; equivalent to `--client-root`. The served index is compared with the checkout containing it instead of the launcher's directory. Read wherever served identity is reported, `woods-mcp-http` included. See [served index identity](MCP_SERVERS.md#served-index-identity). |
| `WOODS_MCP_CLIENT_IDENTITY` | unset | What the client's checkout is, as `main\|linked:HEAD:branch`; equivalent to `--client-identity`, and it needs `WOODS_MCP_CLIENT_ROOT`. Read only when the client root does not resolve here: a different worktree kind, HEAD or branch from the served checkout is refused as a mismatch (`client_identity_differs`). The generated container entry sets it. See [served index identity](MCP_SERVERS.md#served-index-identity). |
| `WOODS_MCP_CLIENT_ROOT_MAP` | unset | Bind mounts between the client's file system and the server's, as `HOST_PREFIX=CONTAINER_PREFIX` entries separated by `:`; repeated `--client-root-map` flags are the same. `WOODS_MCP_CLIENT_ROOT` is read through the longest whole-segment host prefix, compared case-sensitively; a client root under no prefix, or mapped to a path missing here, is refused as a mismatch. Ignored, with one warning, when no client root is given; the `--client-root-map` flag without one is a usage error. A malformed entry stops `woods-mcp-start` with a usage error. See [Docker process and path rule](MCP_SERVERS.md#docker-process-and-path-rule). |
| `WOODS_MCP_HYDRATION_WAIT_SECONDS` | `30` | Longest a tool call waits for the server's background cache warm-up before answering from the cold reader (lexical `codebase_retrieve` answers a retryable `warming` result instead). The warm-up starts after the `initialize` handshake is answered; `woods_status` reports it under `hydration`. See [startup and cache hydration](MCP_SERVERS.md#startup-and-cache-hydration). |
| `WOODS_MCP_LOOKUP_MAX_CHARS` | `40000` | Characters per page of a full `lookup` answer, counting the whole page text sent (position lines, JSON envelope and escapes included; at least 1000). A unit whose rendering is longer comes in pages; nothing is dropped, and each page says which `page` and `answer_id` to ask for next (a later page is refused if the unit changed in between). `0` turns paging off. A call can pass `max_chars` to override it. |
| `WOODS_ALLOW_AUTODETECT` | unset | **Deprecated no-op.** Auto-detect is now the default; accepted for backward compatibility only. |
| `WOODS_SEARCH_MAX_SCAN` | unset | Exact number of unit bodies a metadata/source_code `search` may read. Unset, search reads every candidate unit in the requested types, stopping early only past 256 MiB of unit JSON or 10 seconds (about 2.5x a 10k-unit index; see [search completeness](MCP_SERVERS.md#search-completeness)). Setting it replaces both caps with this count. A stopped scan sets `partial: true`, reports `scan.scanned_units` of `scan.candidate_units` and `scan.limit_hit`, and an empty partial answer is not evidence of absence. |
| `WOODS_REVERSE_INCLUDES_TESTS` | unset | Overrides `reverse_includes_tests` for the Index Server: whether the `dependents` headline counts mapped tests. See [dependents headline](#dependents-headline). |
| `WOODS_DOMAIN_CLUSTERS_LIMIT` | `20` | Default number of clusters `domain_clusters` returns per call when `limit` is not passed. |
| `WOODS_DOMAIN_CLUSTERS_MEMBER_LIMIT` | `50` | Default number of members, entry points and boundary edges `domain_clusters` lists per cluster when `member_limit` is not passed. |
| `WOODS_SNAPSHOTS` | unset | Set to `"true"` to force-enable temporal snapshot storage, even without a pre-existing SQLite database. |
| `WOODS_ALLOW_PURGE` | unset | Set to `"1"` to override the 30%-deletion purge guard in `woods:embed`/`woods:embed_incremental`. |
| `WOODS_PAYLOAD_RETENTION` | `3` | How many past generations' payload directories (`payloads/gen-N/`) to retain, and — when the JSON snapshot store is in use — how many temporal snapshots (`snapshots/`) to keep. JSON snapshot retention counts corrupt or unreadable SHA-named files and prunes them first; the just-captured snapshot is protected. Cleanup failures are non-fatal. A payload pinned by an active reader process is kept temporarily beyond this bound and reconsidered after the pin is released. In supporting versions, persistent `woods:pin[N]` pins also survive process exits and are retained beyond this budget until `woods:unpin[N]`; see [persistent retention pins](INDEX_LAYOUT.md#persistent-retention-pins). |
| `WOODS_ALLOW_FLAT_FALLBACK` | unset | Set to `"1"` to let a full extraction that cannot open a payload directory publish a flat index into the output root. Without it the run raises and the last good generation stays published. The flat publish is not atomic and logs a warning. Incremental runs ignore it. See [Payload directory failure](INDEX_LAYOUT.md#payload-directory-failure). |
| `WOODS_MCP_CACHE_TTL_MS` | `10000` | Cache TTL advertised in tool result `_meta`. `0` disables caching. |
| `WOODS_NO_UPDATE_CHECK` | unset | Set to `"1"` to skip the `woods_status` RubyGems version check. |
| `XDG_CACHE_HOME` | `~/.cache` | Base directory for the best-effort update-check cache (`$XDG_CACHE_HOME/woods/update_check.json`). An unset or empty value uses `~/.cache`; if the home directory cannot be resolved, Woods falls back to the system temporary directory. |
| `OPENAI_API_KEY` | n/a | When set and no embedding provider is configured, the server auto-enables OpenAI-backed semantic search with in-memory stores. |
| `OLLAMA_BASE_URL` | `http://localhost:11434` | Probed (`GET /api/tags`, 500ms timeout) when no embedding provider is configured. A reachable instance auto-enables local semantic search. |
| `OLLAMA_EMBED_MODEL` | `nomic-embed-text` | Model to use when Ollama is auto-detected. |
| `WOODS_QDRANT_URL`, `WOODS_QDRANT_COLLECTION`, `WOODS_QDRANT_API_KEY` | n/a | Override/require Qdrant connection settings when a pgvector/Qdrant-backed index is served outside its host application (no `Woods.configuration` available). |
| `WOODS_PG_URL` | n/a | Required when a pgvector-backed index is served outside its host application. |

**MCP index path precedence (included in Woods `2.0.0`):** positional
argument → `WOODS_DIR` → `WOODS_OUTPUT` → current directory for `woods-mcp`
and `woods-mcp-http`. `woods-mcp-start` still requires one of the first three,
or `--checkout`; it never silently selects the current directory. An explicitly empty
`WOODS_DIR` remains an invalid override rather than falling through. Earlier
versions accept the positional path or `WOODS_DIR`; use an explicit path for
portable client configuration.

Paths are resolved in the MCP process's working directory and filesystem.
A published index can have `generation.json` pointing to a payload's
`manifest.json`; a root `manifest.json` is only the legacy flat layout. If
startup cannot find a manifest, check the reported directory and point at the
existing index before deciding another extraction is needed.

### Rake tasks

| Variable | Default | Purpose |
|----------|---------|---------|
| `MAX_DEPTH` | `5` | Maximum dependency traversal depth for `woods:flow[EntryPoint]`. Parsed as an integer. |
| `FORMAT` | `markdown` | Output format for `woods:flow[EntryPoint]`. Set to `json` for pretty-printed JSON; every other value uses Markdown. |

### HTTP transport (`woods-mcp-http`)

| Variable | Default | Purpose |
|----------|---------|---------|
| `WOODS_MCP_HTTP_TOKEN` | unset | Bearer token required for non-loopback binds; startup refuses without one. A token shorter than 32 characters is refused before hydration with a `ConfigurationError` (exit 2). |
| `WOODS_MCP_HTTP_ALLOWED_ORIGINS` | loopback only | Comma-separated origin allow-list. |
| `WOODS_MCP_HTTP_STATELESS` | `1` (stateless) | Set to `0`/`false`/`no` to restore session-based mode. |

### Console server (`woods-console-mcp`)

| Variable | Default | Purpose |
|----------|---------|---------|
| `WOODS_CONSOLE_CONFIG` | `~/.woods/console.yml` when present | Explicit launcher YAML path. An explicit missing path fails startup. |
| `WOODS_CONSOLE_MCP_TOKEN` | unset | Bearer token for the embedded Rack middleware; see `console_mcp_token` above. |
| `WOODS_CONSOLE_UNSAFE_EVAL` | unset | Legacy setting. The exact value `true` requests unavailable eval capability and fails server construction closed. |

### Watch daemon (`woods:watch`)

| Variable | Default | Purpose |
|----------|---------|---------|
| `WOODS_IGNORE_WATCH` | unset | Set to `"1"` to make `woods:incremental`/`woods:clean`/`woods:hook_refresh` proceed even when a daemon is (or claims to be) running. For `woods:incremental` this removes daemon coverage: a git range that fails to resolve then exits 1 instead of standing down (see [Incremental Extraction](./INCREMENTAL_EXTRACTION.md#exit-behavior-in-ci-chains)). |
| `WOODS_LOCK_WAIT` | `Watch::Daemon::LOCK_STALE_TIMEOUT` (600s) | How long a rake writer waits for `PipelineLock` before exiting non-zero. |
| `WOODS_WATCH_POLL` | auto-detected | Set to `"1"`/`"0"` to force/disable polling mode (vs. `listen` gem, e.g. in a container without inotify). |
| `WOODS_WATCH_POLL_INTERVAL` | `1.0` (seconds) | Positive, finite delay between polling scans; also used on native-watcher fallback. Does not force polling. Larger values reduce scan frequency and can delay detection and shutdown. |
| `WOODS_WATCH_DEBOUNCE` | `0.4` (seconds) | Delay before processing a batch of file-change events. |
| `WOODS_WATCH_FULL_THRESHOLD` | `50` | Number of changed paths in one batch that triggers a full extraction instead of incremental. |
| `WOODS_WATCH_IDLE_TIMEOUT` | unset (no timeout) | Seconds of inactivity before the daemon exits. |
| `WOODS_WATCH_CATCH_UP` | `1` (enabled) | Set to `"0"` to skip generation-watermark catch-up on daemon start. |
| `WOODS_WATCH_TRUST_FOREIGN_HOST` | unset (disabled) | Set to `"1"` in each task/MCP reader to trust a foreign daemon's heartbeat for up to 15 minutes, without a local pid check. See [cross-host liveness](WATCH_DAEMON.md#cross-host-liveness) for clock bounds, degraded coverage, and startup limitations. |

### Managed watcher startup

**Included in Woods `2.0.0`.** `woods-watch` wraps the raw task for native
Foreman/Puma lifecycle management. `--root PATH` selects the application working
directory; `--boot-timeout SECONDS` defaults to `300` and bounds boot/handshake,
not extraction. Explicit child argv follows `--`. Output-directory precedence
remains `WOODS_OUTPUT`, then `Woods.configuration.output_dir`.

Managed mode requires `WOODS_WATCH_IDLE_TIMEOUT` to be unset, preserves one owner,
and never takes over a conflicting daemon. The optional Puma adapter only starts
in its finalized development environment. See [startup and installation](WATCH_DAEMON.md#managed-development-startup)
for the generator's explicit modes, portable receipt, update/removal, and the
separate supervision status. Raw task settings above remain compatible.

**Included in Woods 2.1 (#591):** blank/whitespace-only idle timeouts count as
unset consistently. `woods-watch --recover-claim INDEX --claim-token TOKEN`
provides explicit recovery only for a matching abandoned managed lifetime lease;
see [ownership recovery](WATCH_DAEMON.md#recovering-an-abandoned-managed-claim).

### Opt-in plugin refresh hooks

These settings control the plugin shell worker. Check installed
`woods:hook_refresh` support first; the task is included in Woods `2.0.0`.
See [hook coverage and retry](WATCH_DAEMON.md#hooks-for-agent-sessions) and
[optional context limits](WATCH_DAEMON.md#optional-bounded-context-hints).

| Variable | Default | Purpose |
|----------|---------|---------|
| `WOODS_HOOKS_ENABLED` | unset (disabled) | Exact `1` enables the refresh/session hooks when an index exists. |
| `WOODS_HOOKS_DISABLED` | unset | Exact `1` disables both refresh and optional context hooks. |
| `WOODS_HOOK_CONTEXT_ENABLED` | unset (disabled) | Exact `1` enables separate bounded Claude orientation/impact hints; independent of refresh enablement. |
| `WOODS_HOOK_CONTEXT_COMMAND` | `bundle exec woods-hook-context` | Installed helper argv prefix; startup counts toward the fixed context deadline. Use a wrapper for quoting/container environment. |
| `WOODS_HOOK_CONTEXT_ROOT` | payload cwd | Explicit runtime-visible application root for context path mapping; set inside a container when host paths differ. |
| `WOODS_HOOK_CONTEXT_DEADLINE_MS` | `850` | Private process-group deadline for the context hint, integer 100–5000 ms; other values keep the default. The helper stops at three quarters of it. Raise it only on a host where the helper's startup needs more headroom: every millisecond is added to a supported tool call. |
| `WOODS_HOOK_RAKE` | `bundle exec rake` | Application command prefix; supports `docker compose exec -T app bundle exec rake`. Use a wrapper for shell quoting or explicit container environment. |
| `WOODS_SOURCE_CAPTURE` | internal | Private, one-use `woods-extract` child handoff. Do not set or persist this variable manually; see [source freshness](SOURCE_FRESHNESS.md). |
| `WOODS_HOOK_TIMEOUT_SECONDS` | `600` | PostToolUse worker deadline (SessionStart uses a fixed ten seconds), integer 1–3600 seconds; failed/deferred batches remain queued. Docker-side cancellation requires separate verification. |
| `WOODS_HOOK_LOCK_STALE_SECONDS` | `1800` | Age used only to reclaim legacy empty mkdir locks; live PID owners are never reclaimed merely by age. |

`woods:hook_refresh[<base64 JSON>]` is the internal plugin transport. Version 1
contains `output` and an `events` array of `{path, operation}` records; paths are
application-relative and operations are `add`, `update`, `delete`, or `move`.
The task validates inputs, defers active daemons with exit 75 before Rails boot,
and checks publication failure before acknowledging work. Use ordinary extraction
tasks for manual refreshes; hook transport is not a general shell execution API.

### Extraction rake tasks

The separate `woods-extract` launcher captures before Rails configuration runs:
custom `output_dir` applications must supply matching `--output` or `WOODS_OUTPUT`.
Its implicit default is `tmp/woods`; the Woods 2.1 #591 guard refuses a finalized
configuration mismatch before publication. See [launcher output selection](SOURCE_FRESHNESS.md#establish-a-fresh-baseline).

| Variable | Default | Purpose |
|----------|---------|---------|
| `WOODS_OUTPUT` | `Woods.configuration.output_dir` | Overrides the output directory for extraction/watch and embedding tasks without editing the initializer; embedding also places its default SQLite metadata database there. Explicit database options take precedence. |
| `CHANGED_FILES` | unset | Comma-separated explicit changed-path list for `woods:incremental`; when set, git range resolution is skipped entirely. Without it or a CI range, the default `git diff HEAD~1` also includes uncommitted changes to tracked files (see [Incremental Extraction](./INCREMENTAL_EXTRACTION.md#which-changes-the-task-sees)). |
| `CI_COMMIT_BEFORE_SHA`, `CI_COMMIT_SHA` | unset (GitLab) | Build the diff range `<before>..<after>` for `woods:incremental`. A zero before-SHA (new branch) makes the range unresolvable, which exits 1 unless a running daemon covers the index. |
| `GITHUB_BASE_REF` | unset (GitHub Actions) | Build the diff range `origin/<ref>...HEAD` for `woods:incremental`; an unfetched ref makes the range unresolvable, same exit behavior. |
| `RAILS_ENV` | `development` | Rails environment the rake tasks boot in. |
| `WOODS_PROFILE` | unset | Set to `"1"` to log disjoint `[Woods] [profile] <phase> in N.NNs` durations, including git enrichment, reconciliation, payload sync, pointer publication (`publish`) and retention (`payload prune`). Separate `[profile total]` lines report whole extraction wall time, including unprofiled setup and failed runs; never add these totals to phase durations. Excludes process/Rails boot before extraction. Off by default. |
| `WOODS_GIT_DIR` | unset | Absolute path passed directly to Git's `--git-dir`, selecting that directory's `HEAD`. For a linked worktree use its `worktrees/<id>` directory inside the complete shared Git layout. Wins over the repository Woods would otherwise find, at all three of its git call sites: per-unit `commit_count`/`change_frequency` (enrichment), `manifest.json`'s `git_branch`/`git_sha` (provenance), and the `woods:incremental` diff range. All three build their command line with `Woods::GitCommand.argv`. |
| `GIT_BRANCH`, `GIT_SHA` | unset | Provenance for a checkout with no `.git` at all (a source tarball, a Docker `COPY` that excludes it). Ignored when a `.git` is present but unresolvable, so a stale build arg cannot mask a worktree. |

For linked worktrees in containers, preserve access to the complete shared
Git directory and the worktree-specific HEAD. A same-path mount that resolves
the existing `.git` pointer needs no override. For a relocated complete layout,
set `WOODS_GIT_DIR=/mounted-common/worktrees/<id>`, deriving `<id>` from Git's
worktree metadata rather than the branch name. Selecting `/mounted-common`
itself selects the primary checkout's HEAD and can produce incorrect history,
provenance, and incremental paths. See the canonical
[worktree mount and verification steps](TROUBLESHOOTING.md#git-directory-mounts-for-linked-worktrees).

Git subprocesses inherit Git's own environment variables, so inspect existing
`GIT_DIR` and `GIT_COMMON_DIR` settings when resolving layout problems.
If HEAD cannot be resolved, enrichment omits the Git keys and provenance is
`"unknown"` for a present but unresolvable `.git`; one warning names the cause.
After correcting the layout, run a full extraction to refresh retained metadata.

### Exporters

| Variable | Default | Purpose |
|----------|---------|---------|
| `NOTION_API_TOKEN` | `config.notion_api_token` | Overrides the configured Notion token. |
| `WOODS_NOTION_FORCE` | unset | Set to `"1"` (or pass `force_full: true`) to ignore the Notion sync manifest for one run and re-check every page. |
| `UNBLOCKED_API_TOKEN`, `UNBLOCKED_COLLECTION_ID`, `UNBLOCKED_REPO_URL` | `config.unblocked_*` | Overrides the configured Unblocked connection settings. |
| `UNBLOCKED_DAILY_BUDGET` | `1000` | Per-run call cap for `woods:unblocked_sync`. |
| `UNBLOCKED_FORCE_FULL_SYNC` | unset | Set to `"1"` to re-push every Unblocked document, ignoring the unchanged-hash skip. |
| `UNBLOCKED_FORCE_PURGE` | unset | Set to `"1"` to bypass the Unblocked 30%-deletion guard. |
| `WOODS_MARKDOWN_DIR` | `<output_dir>/markdown` | Output folder for `woods:markdown`. |
| `WOODS_MARKDOWN_OBSIDIAN` | `false` | Write the Obsidian flavor (wikilinks, tags, `.obsidian/` config). |
| `WOODS_MARKDOWN_INCLUDE_FRAMEWORK`, `WOODS_MARKDOWN_INCLUDE_SOURCE` | `false` | Include framework units / full source in the export. |
| `WOODS_MARKDOWN_FORCE_PURGE` | unset | Bypass the 30%-deletion guard on the stale-note sweep. |
| `WOODS_OBSIDIAN_VAULT`, `WOODS_OBSIDIAN_INCLUDE_FRAMEWORK`, `WOODS_OBSIDIAN_INCLUDE_SOURCE`, `WOODS_OBSIDIAN_FORCE_PURGE` | unset | Legacy names, read when the matching `WOODS_MARKDOWN_*` variable is unset. `WOODS_OBSIDIAN_VAULT` defaults the deprecated `woods:obsidian` task to `<output_dir>/obsidian_vault`. |

The `woods-mcp` bootstrapper emits a one-line STDERR banner at startup indicating whether semantic search is enabled and which provider is active. If no key/instance is found, pattern search still works and `codebase_retrieve` surfaces an actionable fix message.

## Git enrichment history

Woods 2.0 requires **Git 2.31 or newer** for optional per-unit git
metadata. Extraction still succeeds when git is unavailable or history cannot
be read completely. Git enrichment is omitted in either case; a failed or
incomplete streamed history read logs a warning.

Per-unit enrichment also requires a non-shallow repository. A shallow checkout
or a failed repository-depth probe omits enrichment with one warning per
extractor instance. Fetch complete history (`git fetch --unshallow`, or
`actions/checkout` with `fetch-depth: 0`) and run full extraction to refresh
retained metadata. If depth cannot be verified, check git access and version.
A source archive without a repository remains quiet.

Full and incremental extraction use one streamed `HEAD` history walk, restricted
to the last 365 days by git's `--since` traversal. Only requested app-owned paths
are retained. Woods resolves a commit SHA before the walk and uses it for that
run's history, commit table, manifest `git_sha`, and `git_enrichment.head_sha`.
The manifest branch is captured with that revision. A failed capture remains
unavailable for that run, even if Git access recovers before publication.
Later commits are picked up on the next run, including when an extractor
instance is reused. Retained unit facts remain identified as retained rather
than newly verified at that SHA.

Commit counts and contributors describe **HEAD-reachable touched-path
events**, independent of which other paths are requested:

- A root commit compares with an empty tree; a normal commit compares with its parent.
- A merge compares with its first parent, while traversal still visits all parents.
  A normal merge can therefore count both a side commit and the merge that introduces
  its change. An `ours` merge touches no paths itself, but its side commits remain
  reachable and count. A conflict-resolution merge counts when its result differs
  from the first parent.
- Renames are deletion/addition events at exact current names; Woods never follows
  previous names. Unmerged branches, remote-only refs, and checkpoint refs are excluded.
  The one exception is the `:new` classification: a file's creating commit on HEAD's first-parent chain is checked
  with git's rename detection when it also deletes a path, and a merge is followed into its other parents, so a
  file renamed from older content is not `:new`. A file no commit on that chain adds is not `:new` either.
- `change_frequency` uses total events and events newer than 90 days. Contributors
  and recent commits retain their existing top-five limit; recent commits and
  `last_modified` follow git's traversal order, not a separate global timestamp sort.

**Compatibility:** merge-related counts, authors, recent commits, and derived
churn analysis can differ from the old 500-path batches, which used git's
pathspec history simplification. This is an intentional semantics change.
Run a full extraction after upgrading to replace retained incremental metadata
consistently. No configuration key enables the new policy; rollback uses the
previous gem plus a full extraction. Shallow checkouts still provide truncated
history; fetch the complete history for complete 365-day evidence.

The single walk removes repeated pathspec matching. Its end-to-end speedup on
the original #305 host has not yet been measured.

## Database compatibility

All storage options work with both MySQL and PostgreSQL, except:

- **pgvector**: PostgreSQL only (requires the pgvector extension)
- **SQLite metadata store**: uses a standalone SQLite database file, independent of your app's database

See [BACKEND_MATRIX.md](BACKEND_MATRIX.md) for the full compatibility matrix.

### Explicit retrieval and discovery scope

On a server whose tool schema advertises them, `packages` and `source_paths` narrow
`search` and `codebase_retrieve` before candidate limits. These are per-call
arguments, not configuration settings. Inspect applied scope and completeness;
a narrow graph query can omit relevant cross-boundary dependencies. See the
[scope contract](RETRIEVAL_GUIDE.md#explicit-package-and-source-path-scopes) for
root/nested ownership, path normalization, errors, storage support, and cost.
