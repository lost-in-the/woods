- Update `Woods::MCP::IndexReader` generation identity and cache epoch atomically during adoption so concurrent
  reads cannot cache an older payload under a newer generation.
- Bind memoized identifier sets to their exact cached entries snapshot so late pre-reload searches cannot hide
  reloaded typed units.
- Preserve fresh-generation unit cache entries when older reads finish, and reuse concurrently published domain
  clusters without evicting unrelated cached results.