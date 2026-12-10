- Harden git subprocess invocations with `core.fsmonitor=false`, `core.hooksPath=/dev/null`, `core.pager=cat`,
  `diff.external=`, `protocol.ext.allow=never`, `protocol.file.allow=never`, `core.sshCommand=false`, `--no-ext-diff`,
  and safe ref validation.
- Enforce `SourceFile.read_contained` symlink containment and `SafeYaml` alias-bomb bounds across file-reading
  extractors, and redact sensitive runtime middleware arguments in `MiddlewareExtractor` (`MiddlewareArgument`).
- Harden `HostGuard` against hex/octal/shorthand IPv4 and unbracketed IPv6, block `::ffff:0.0.0.0` in `Qdrant`,
  reject path/query/control injection in Qdrant collection names (while allowing `.` and `@`), and redact credentials
  in provider and `ProviderUnreachable` error messages.
- Require a non-empty `Host` header in `OriginPolicy` (HTTP/1.0 requests without `Host` now return 403), validate
  Docker Compose service names in `ClientEntry`, and harden `plugin/hooks/woods-refresh.sh` against symlinked output
  directories and queue entries.
- Enforce `IndexFile` containment on `PublishedIndex` generation catalogs and SQLite metadata-store subdirectories
  (GHSA-rpgc-qqc3-hw7h), and keep `ConnectionOwnership` exchange locking across HTTP providers (GHSA-cgjr-cr5w-6qq3).
- Bound MCP `IndexReader#search` regex timeouts (`0.1s`), Phase-1 wall-clock scans, and Ruby < 3.2 literal fallback
  for quantified/backreference patterns (reported in `:note`), strip control/bidi characters in `ServedIdentity` and
  hook context, and sanitize Mermaid diagram output in `Diagrams` and `RubyAnalyzer::MermaidRenderer`.
- Raise runtime dependency floors to `json >= 2.21.2, < 3` and `msgpack >= 1.8.7, < 2`, update `SECURITY.md` to list
  `2.2.x` as the current release line, and bump `site/Gemfile.lock` `addressable` to `2.10.0`.
