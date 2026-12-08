# Woods Setup: Optional Retrieval, Embeddings & Woods Map

Read this reference only when the user asks for ranked retrieval, embeddings, or Woods Map.
Obtain explicit approval before adding Ollama, OpenAI, pgvector, Qdrant, secrets, HTTP transport,
or purge overrides.

## 1. Provider-free lexical retrieval (recommended first opt-in)

Verify `Woods::Configuration#retrieval_mode` is supported by the installed gem, then set
`WOODS_RETRIEVAL_MODE=lexical` in the MCP server process environment (Rails initializers are not
loaded by `woods-mcp`). Restart the MCP server and confirm `woods_status.retriever.mode` reports
`lexical`. Semantic mode remains the default unless lexical is explicitly set.
Reference: [embedding-free lexical retrieval](https://github.com/lost-in-the/woods/blob/v2.2.0/docs/RETRIEVAL_GUIDE.md#embedding-free-lexical-retrieval).

## 2. Semantic embeddings & vector stores

- **`:local` preset:** avoids cloud API keys, requires the `sqlite3` gem, a running Ollama
  service, and a pulled model (`ollama pull nomic-embed-text` by default). `:shared_filesystem`
  avoids `sqlite3` while still using Ollama.
- **pgvector:** provider output dimensions and migration width must match within `1..2,000`.
  `text-embedding-3-large` (3,072 default) requires an explicit smaller dimension or another
  backend — never silently truncate vectors.
  Reference: [pgvector](https://github.com/lost-in-the/woods/blob/v2.2.0/docs/CONFIGURATION_REFERENCE.md#pgvector-postgresql).
- **Token limits:** Woods 2.1+ splits complete prefixed inputs and requests Ollama
  `truncate: false`; consult the installed embedding guide rather than assuming a tokenizer gem
  gives exact counts for every model.
- **Verification:** Structural `ready` does not prove embeddings exist. Confirm `woods:embed`
  completed, check `woods_status.retriever.corpus`, and verify a real `codebase_retrieve` call.

## 3. Optional Woods Map (visual browser UI)

After `woods:extract` and `woods:validate` pass, offer `woods-map` (`~> 0.1`, requires Woods
`>= 2.2.0, < 2.3.0.a`) when the user wants a browser explorer over the published index. Route all
mounting, fail-closed remote auth, and optional RubyLLM Guide configuration through the
`woods-map` skill.
