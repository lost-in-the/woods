- Support Rails multi-DB migration directories (`db/*_migrate/*.rb` and `db/*_migrate/**/*.rb`) across
  `MigrationExtractor` (preserving bare class names for `db/migrate` and qualifying secondary `db/<db>_migrate` units
  as `<db>:<ClassName>` with `metadata[:database]`), `DatabaseTableExtractor` triggers, `PathDispatcher`,
  `ReloadPolicy`, and the generated plugin hook predicate.
