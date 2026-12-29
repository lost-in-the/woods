- Add opt-in `:hybrid_ltr` retrieval mode (`config.retrieval_mode = :hybrid_ltr`, `WOODS_RETRIEVAL_MODE=hybrid_ltr`)
  combining hybrid RRF (`Retrieval::HybridLtrExecutor`), a pure-Ruby 21-feature linear reranker
  (`Retrieval::LtrScorer` with `bge_m3` and `nomic` weight profiles), budget-aware context packing
  (`ContextAssembler` `budget_aware_packing: true` with tight-budget rank #1 share cap), pre-filter exclusion and
  `snapshot_version` tracking on `Storage::VectorStore::InMemory`, a `3800`-token default budget when
  `max_context_tokens` is unset, and `woods-mcp-config` skill preflight guidance (plugin `2.4.1`).
