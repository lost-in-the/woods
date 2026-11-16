- Overlapping semantic retrievals over HTTP no longer receive each other's results.
  `woods-mcp-http` runs tool calls on its Rack server's request threads, and every call shares one embedding provider.
  The Ollama and OpenAI adapters, and the Qdrant store, kept one persistent connection with no lock.
  A second call could write its request behind an unanswered one and read the first call's response.
  Each call then answered `codebase_retrieve` with results ranked for the other call's query, with no error.
  Each adapter now holds a per-instance lock across the whole exchange: client creation, the request, the response
  read, a discard and the one retry.
  A connection opened before a fork is no longer reused or closed by the child; the child opens its own.
  The pgvector store now runs every statement on its one ActiveRecord connection under the same kind of lock.
  Two concurrent searches on that shared connection used to hang one caller or fail with an error.
  Affected: semantic retrieval served by `woods-mcp-http` with more than one server thread (Puma's default is five),
  in stateless or session mode, and Qdrant- or pgvector-backed searches in that server.
  Not affected: the stdio server, which handles one request at a time, and lexical mode, which calls no provider.
  Workaround until upgrading: run `woods-mcp-http` with `PUMA_MAX_THREADS=1`.
  A host-injected provider or store must be thread-safe on its own; see the configuration reference.
