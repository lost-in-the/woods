- The Ollama and OpenAI adapters and the Qdrant store now give their persistent connection to one request at a time.
  `woods-mcp-http` runs tool calls on several server threads, and they share one provider and one store.
  Each adapter holds a per-instance lock across the whole exchange: client creation, the request, the response
  read, a discard and the one retry.
  A connection is reused only after an exchange that completed normally; any other exit closes it.
  A connection opened before a fork is not reused or closed by the child; the child opens its own.
  Waiting for a busy connection has a deadline, `connection_wait_timeout` (default 30 s).
  A caller still waiting at the deadline fails at once with `embedding provider busy` (`Qdrant store busy` for Qdrant).
  The embedding error is not retried, and the retry wrapper's circuit breaker counts it, so after five consecutive
  failures new semantic calls are refused at once for a minute.
  The pgvector store runs every statement on its one ActiveRecord connection under the same kind of lock.
  It reconnects only a connection Woods opened itself (`WOODS_PG_URL`), never one the host passed in.
  The in-memory vector store locks writes against searches.
  This applies to semantic retrieval in `woods-mcp-http`; the stdio server and lexical mode are unchanged.
  Until upgrading, run `woods-mcp-http` with `PUMA_MAX_THREADS=1`.
  A host-injected provider or store must be thread-safe on its own; see the configuration reference.
