- Update `Woods::MCP::IndexReader` generation identity and cache epoch atomically during adoption so concurrent
  reads cannot cache an older payload under a newer generation, and fix polymorphic `belongs_to` schema diagram
  filtering.
