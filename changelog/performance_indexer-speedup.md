- Speed up full and incremental extraction with sharded multi-process `ForkPool`
  extraction, overlapped async unit JSON writes and commit-table builds, parallel
  `StableReader` + `Collector` source-reference parsing with verified-source
  buffering, threaded cold source hashing and `PayloadStore` clone/prune,
  `git log` literal pathspec filtering and fast byte-dispatch `GitLineStats`,
  run-scoped Active Record schema-read and route-helper caching, direct Prism
  callback analysis, payload-free early cutoff (including inlined-concern models,
  cutoff-scoped reference/doc passes, and partial `graph_analysis` reuse),
  unified deep-frozen inode caches, runtime YJIT activation (opt-out
  `WOODS_YJIT=0`), and faster graph analysis and serialization.
