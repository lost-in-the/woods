- Update `Woods::MCP::IndexReader` generation identity and cache epoch atomically during adoption so concurrent
  reads cannot cache an older payload under a newer generation, and fix polymorphic `belongs_to` schema diagram
  filtering.
- Bind `Woods::MCP::IndexReader` memoized identifier sets to their exact cached entries snapshot so late pre-reload
  searches cannot hide reloaded typed units.
