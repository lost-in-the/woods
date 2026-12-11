- Harden Console SQL & policy enforcement against PostgreSQL `--\r` line-comment termination, multiline `E'...'` string
  continuations, `IS DISTINCT FROM` clause-tracking bypasses, qualifier-independent row-accepting attribute-notation
  functions (built-in + live `pg_proc` catalog) and `alias.*` function arguments (GHSA-grgf-cm4c-6pm9), 3-part
  catalog/composite table references, keyword-named columns in FROM/JOIN clauses, parenthesized comma-joins,
  `NATURAL JOIN` / SQLite `MATCH`,
  `sqlite_*` / `dbstat` system catalogs (enforced even when `console_blocked_tables` is empty), comment-hidden
  `EXPLAIN ANALY[SZ]E` / `FOR CONNECTION` / executable comments, `repeat`/`lpad`/`rpad`, un-gated `console_schema` /
  `console_pluck(distinct: true)`, case-insensitive redaction, decoded URL/Base64 credential scanning, and `0o600`
  audit logs.
- Harden git subprocess invocations (`core.fsmonitor=false`, `core.hooksPath=/dev/null`, `core.pager=cat`,
  `diff.external=`, `protocol.ext.allow=never`, `protocol.file.allow=never`, `core.sshCommand=false`, `--no-ext-diff`,
  and safe ref validation), enforce `SourceFile.read_contained` and `SafeYaml` alias-bomb bounds across extractors,
  and redact runtime middleware secrets (`MiddlewareArgument`) and extracted config/rake credentials.
- Enforce `IndexFile` containment on `PublishedIndex` generation catalogs and SQLite metadata-store subdirectories
  (GHSA-rpgc-qqc3-hw7h; concurrent check-then-use replacement is out of scope; note that `cp -al` hard-linked index
  copies are refused by in-place writers) and keep `ConnectionOwnership` exchange locking across HTTP providers
  (GHSA-cgjr-cr5w-6qq3).
- Require a non-empty `Host` header in `OriginPolicy` (HTTP/1.0 without `Host` returns 403), validate Qdrant
  collection names against path/query/control injection (allowing `.` and `@`), block `::ffff:0.0.0.0` and numeric
  SSRF hosts in `HostGuard`, bound MCP search timeouts and Ruby < 3.2 literal fallback (with `:note`), harden
  `plugin/hooks/woods-refresh.sh`, sanitize `RubyAnalyzer::MermaidRenderer`, and raise runtime floors to
  `json >= 2.21.2, < 3` and `msgpack >= 1.8.7, < 2`.
