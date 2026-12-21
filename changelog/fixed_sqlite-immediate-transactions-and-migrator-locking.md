- Use `BEGIN IMMEDIATE` write transactions in `Storage::MetadataStore::SQLite`, stop holding SQLite write locks across
  embedding provider HTTP calls, avoid retrying `SQLITE_BUSY_SNAPSHOT` (517) inside active transactions, and wrap
  `Db::Migrator` steps atomically with a default `busy_timeout` before DDL runs.
