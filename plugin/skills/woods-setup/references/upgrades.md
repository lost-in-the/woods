# Woods Setup: Upgrade Paths & Older Lines

Read this reference only when `bundle info woods` reports an existing Woods installation.

## Upgrading from 1.x to 2.x

Woods 2.0 changes unit identifiers, the atomic publication layout, vector-store reconciliation,
and the MCP surface. Follow [UPGRADING_TO_2.md](https://github.com/lost-in-the/woods/blob/v2.2.0/docs/UPGRADING_TO_2.md):
1. Back up any shared or durable index and agree on a rollback window — never upgrade in place.
   `woods:clean` removes snapshot history inside the output directory as well as index files;
   choose whether to retain history before cleaning.
2. Remove legacy no-op `log_level`, `console_*`, and unsafe-eval settings. Move session-tracer
   configuration into `config/application.rb` before Railtie initialization.
3. After `bundle update woods`, run one full `bin/rails woods:extract` (not incremental — 1.x is
   not a valid baseline) and `bin/rails woods:validate`.
4. If embeddings are enabled, re-embed from scratch into a store matching the model; expect
   identifier churn in exports and saved queries, and re-verify MCP clients.

## Upgrading from 2.0 to 2.1

Keep the last good generation and establish a full baseline with `bin/rails woods:extract` and
`bin/rails woods:validate` before resuming incremental writes. Woods 2.1 writers refuse
incremental extraction against a flat manifest or writer major `< 2` and require rebuilding
embeddings/exports if stored identifiers changed. Restart MCP so readers load the new gem.
Reference: [source-reference baseline](https://github.com/lost-in-the/woods/blob/v2.2.0/docs/INCREMENTAL_EXTRACTION.md#source-reference-baseline-and-upgrades).

## Upgrading from 2.1 to 2.2

1. Remove any Console MCP settings, mounts, and client entries before booting (setting
   `console_mcp_enabled = true` raises `Woods::ConfigurationError` at boot; see
   `woods-console-disable` and [CONSOLE_REMOVED.md](https://github.com/lost-in-the/woods/blob/v2.2.0/docs/CONSOLE_REMOVED.md)).
2. Run one full `bin/rails woods:extract` and `bin/rails woods:validate` before resuming
   incremental writes: Woods 2.2 establishes reference-cache format 10 (`constant_registry` edges
   and `metadata.dynamic_dispatch`), extracts app-owned abstract AR base classes, publishes
   `namespace_files`, and enables tokenized multi-word `search` with pagination.
3. Restart MCP processes and confirm `woods_status.index.woods_version` matches `server.version`.

## Maintenance lines (1.6.x and 2.0.1)

- Applications remaining on 1.6 should follow `1.6.4` and its
  [tagged guides](https://github.com/lost-in-the/woods/blob/v1.6.4/docs/README.md) rather than 2.x
  setup steps.
- Record the installed version, loaded gem path, and locked Git revision for Git-sourced builds;
  updating this plugin never updates the gem or adds 2.1/2.2 capabilities to `2.0.1`.
