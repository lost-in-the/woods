- Compare `source_hash`, `metadata_hash`, and `dependencies_hash` in `Temporal::SnapshotStore#unit_history` and
  `Temporal::JsonSnapshotStore#unit_history` (with additive `changed_facets`), fingerprint watched files in
  `Watch::PollingWatcher` by `(dev, ino, size, mtime, ctime)` at nanosecond precision, and check `ctime` alongside
  `mtime` in `Watch::CatchUp`.
