- A typed unit read raises `IOError` for every listed unit file it cannot read, as its other payload guards do.
  This covers `Woods::PublishedIndex#unit` with a type, `#units` where it reads a unit body, `#each_unit`, and
  `Woods::MCP::IndexReader#find_unit` with a type.
  A missing unit file raised `Errno::ENOENT`, one that would not open raised another `SystemCallError`
  (`Errno::EACCES`; `Errno::ELOOP` for a symlink at the name when it is opened), and one that would not parse or was
  not UTF-8 raised `JSON::ParserError`.
  The message names the file inside the payload and the original error class (`missing unit file:
  models/Post_a5554622.json (Errno::ENOENT)`), and the original error is the `cause`.
  An identifier the index does not list still answers nil, and MCP tools still answer `corrupt_artifact`.
