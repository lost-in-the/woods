- An untyped unit read refuses a unit file it cannot trust, as a typed read already did.
  `Woods::MCP::IndexReader#find_unit(identifier)`, `Woods::PublishedIndex#unit(identifier)`, MCP `lookup` without
  `type`, the `codebase://unit/{identifier}` resource, the `trace_flow` entry check, `framework` and `recent_changes`
  now raise `IOError` (`corrupt_artifact` over MCP) for a unit file or type directory that is a symlink, a body
  naming another identifier, and a file that is missing, unreadable, not UTF-8 or will not parse.
  A deep `search` skips such a unit and reports `unreadable_or_corrupt_source`.
  The flow reader behind `trace_flow`, the `diagram` tool's lifecycle hops, `woods:flow` and `precompute_flows`
  refuses the same unit files, and a unit the dependency graph lists without a file, so the flow or diagram fails
  (`corrupt_artifact`, an aborted run or a best-effort `flow_failures` entry) instead of coming out shorter.
  Index reads whose content can reach a client or an export now share one guarded read (`Woods::IndexFile`): it
  refuses a path that is absolute or leaves the index, a symlink below the index root, and a file that is not a
  regular file, naming the index-relative path and never the file's content.
  A payload or dump directory may still be a link that resolves inside the index root, as the layout documents.
  It covers precomputed flow documents (`trace_flow` reassembles instead), the flow documents an incremental run
  reads back (the run aborts), the legacy embedding input including a linked directory in it (`woods:embed` stops
  as incomplete) and each `_index.json`.
  A refused `dumps/latest` pointer or `woods.json` stops MCP boot with a one-line message, and `woods:embed` and
  `woods:embed_incremental` with one line and exit 1; a vector or metadata dump refused after boot is a failed
  hydration.
  The served artifacts use it too: the manifest, dependency graph, graph analysis, `SUMMARY.md`, `skipped_files.json`,
  `flows/top_level_constants.json` and `git_commits.json` (`corrupt_artifact` over MCP), the flow and impact
  artifacts, the served identity, the boot graph store, task records, snapshots (skipped with a warning, as a corrupt
  one is), session files and the watch and supervision records.
  A `woods.sqlite3` snapshot database, or one of its journal files, that is a link or not a regular file is never
  opened: the server starts without snapshot tools and says why in one line, and an extraction skips its snapshot.
  An incremental run reads the previous generation's unit files, type indexes, graph and flow index the same way
  before it republishes them, and stops instead of copying a file from outside the index into the new generation.
  Seeding a new payload from the published payload or a flat index, and seeding a worktree index, refuse a
  symbolic link or special file in what they copy from, on every platform, instead of copying what it points at,
  and refuse a payload pointer that resolves outside the index.
  Woods also refuses to create, write or remove a file below the index through a directory link: payload stages and
  generations, unit and flow files of a flat publish, `snapshots/`, `tasks/`, `dumps/` and self-map views and
  reports. Only the payload and dump directories may be a link, and only one that stays inside the index, as their
  reads allow. A link to a file is never written through, since each write renames a new file over it, and the
  seeded private key is never moved into a directory linked at its name.
  Every other read of, append to or lock file under the index is guarded the same way: `generation.json` (a linked
  one is an invalid marker), the pipeline lock and its guard, generation pins, task, session and watch claim locks,
  the pipeline guard state, the feedback and Console audit logs, sync manifests, the SQLite metadata database and its
  journals, `woods:validate`, `woods:stats` and `woods:flow`, and the embedding checkpoint.
  A pipeline guard (its state directory and file), a session store (its directory, files and lock, judged before
  every operation) and a pipeline lock built for a directory of its own are judged wherever they are: none of
  those directories may be a link. The index writer's lock lives in the index directory itself, which may be a link.
  A relative guard state or session directory such as `.` is resolved once, when the guard or store is created.
  A guard whose state directory is refused reports `cooldown_state_dir_refused` to the pipeline tools and to
  `pipeline_repair`, naming the remedy (a real `state_dir`), instead of corrupt state.
  A feedback or Console audit log is guarded so when its path is below the index a server serves or below the
  configured output directory; anywhere else, a link or a device such as `/dev/stdout` included, it is opened as
  before. A Markdown or Obsidian vault below the index directory, its default place, is
  never written, read or swept through a linked vault root or a linked directory inside it; a vault configured
  outside the index is used as before.
  A malformed index file is named by its error class, never by the parser's message, which could quote its bytes:
  not in an error, its cause, a warning, a report or a status field such as `woods_status.hydration`.
  `woods:validate`, `woods:stats` and `woods:flow` stop on such a file with one line naming it and the error class.
  Every index file Woods parses, and every row of the SQLite stores in the index, goes through one helper, so the
  error that reaches any output, rake's included, names the file and the class only.
  An index file of the wrong top-level shape, such as an array where an object belongs, is refused the same way
  before any method is called on it. A message about a value read from `woods.json`, a sync manifest, a commit
  table or a dump header names the field and what Woods accepts, never the value it read.
  `woods_status`, boot and reload reasons, the pipeline log and the vault export name an error Woods did not raise
  by its class only, since its message can carry a value read from a file.
  Index-reading rake tasks now exit with one line, instead of raising the error, when an index file holds a value of
  the wrong shape inside it: the line names the error class and the Woods source line; `rake --trace` shows the error.
  A unit file that cannot be read is named by its type directory; a system error names the Woods file it concerns.
  A system error is reported by its class, since its path can carry a name read from the index.
  A worktree seed is staged inside the target index directory, so it is renamed into place on one filesystem; a
  rename that still crosses filesystems falls back to a full extraction with a reason that names no host path.
  Saved impact reports now work in an index directory that is itself a link, as every other index read does.
  These refusals cover symbolic links, files that are not regular files, and in-place writes to a hard-linked file;
  reading a hard-linked file is allowed. Replacing a path between the check and the use is out of scope.
  Woods 1.0.0 through 2.1.0 followed a symlink in the index directory on these reads, so they could return a file
  from outside the index; placing one needs write access to the index directory.
  An identifier the index does not list still answers nil or `not_found`, and an identifier listed under two types
  resolves to the same unit as before.
