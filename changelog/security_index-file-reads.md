- Refuse index files that could make a read return content from outside the index directory.
  Reads of unit files, served artifacts, the `dumps/latest` pointer and the dumps it names, stored configs, legacy
  embedding input, task records, snapshots and the snapshot database, session files, the watch status file, and the
  previous-generation files an incremental run seeds and reads back now refuse a symbolic link below the index root,
  an entry that is not a regular file, and a dump pointer naming anything but one entry of `dumps/`; unit reads also
  refuse a body naming another identifier.
  A refusal is an `IOError` (`corrupt_artifact` over MCP), the caller's existing corrupt-artifact error, or an
  `ExtractionError` before publication, and names only the index-relative path.
  The generation pointer, payload retention locks, lock files, the SQLite metadata database, the pipeline guard state
  file and the session directory are opened the same way wherever they are configured: never through a symbolic link
  at their name, and never as a special file. The guard's state directory, a lock directory of the lock's own and the
  session directory must also be real directories, checked again before every session operation; a lock in the index
  directory itself works when that directory is reached through a link, as every index read does.
  A relative guard state or session directory such as `.` is resolved once, when it is created. A guard whose state
  directory is refused reports `cooldown_state_dir_refused` to the pipeline tools and to `pipeline_repair`, naming the
  remedy (a real `state_dir`), instead of corrupt state, and an unreadable state file is reported as permission denied.
  The feedback and audit logs follow that rule below the configured output directory or an index directory they are
  given, and the feedback log also below the index a server serves; elsewhere they are opened as before, so a log at
  `/dev/stdout` still works.
  An Obsidian vault below the index directory, its default location, is refused when it or a directory on the way to
  it is a symbolic link, and its sweep never reads or deletes a note through a link; a vault configured outside the
  index is written as before.
  Before Woods creates, writes or removes files below the index root (payloads, type directories, `flows/`,
  snapshots, task records, session files and `dumps/`), every existing directory there must be a real directory (a
  payload or dump directory may also be a symbolic link resolving inside the index root), so a run never writes into or
  deletes from a directory outside it.
  These refusals cover symbolic links, files that are not regular files, and in-place writes to a hard-linked file;
  reading a hard-linked file is allowed.
  A malformed index file is named by its error class, never by the parser's message, which could quote its bytes: in
  errors and their causes, warnings, `woods:validate` reports, the watch status, `woods_status`, task records and a
  malformed `woods.json`, which stops the server with one configuration line.
  `woods:validate`, `woods:stats` and `woods:flow` stop on such a file with one line naming it and the error class.
  Every index file Woods parses, and every row of the SQLite stores in the index, goes through one helper, so the
  error that reaches any output, rake's included, names the file and the class only.
  An index file of the wrong top-level shape, such as an array where an object belongs, is refused the same way
  before any method is called on it. A message about a value read from `woods.json`, a sync manifest or a dump
  header names the field and what Woods accepts, never the value it read.
  `woods_status`, boot and reload reasons, the pipeline log and the vault export name an error Woods did not raise
  by its class only, since its message can carry a value read from a file.
  Index-reading rake tasks now exit with one line, instead of raising the error, when an index file holds a value of
  the wrong shape inside it: the line names the error class and the Woods source line; `rake --trace` shows the error.
  A unit file that cannot be read is named by its type directory; a system error names the Woods file it concerns.
  A system error is reported by its class, since its path can carry a name read from the index.
  A payload moved to a new generation number is renamed into place, never moved into an existing entry at its name.
  Woods 1.0.0 through 2.1.0 are affected; placing such a file requires write access to the index directory.
