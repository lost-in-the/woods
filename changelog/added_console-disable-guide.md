- `docs/CONSOLE_MCP_SETUP.md` keeps a "Turning the Console off" section for applications on Woods 2.1.x and 1.6.x,
  and routes Woods 2.2.0 and later to `docs/CONSOLE_REMOVED.md`.
  It covers the switch, the MCP client entry, a hand-written Rack mount, the token, the launcher file and processes,
  ends with the 2.1.x/1.6.x disabled check, and lists what differs on Woods 1.6.x.
  A new plugin skill, `woods-console-disable` (plugin 2.3.94), finds each of those places in an application.
  It routes Woods 2.2.0+ cleanup through `docs/CONSOLE_REMOVED.md` (verifying the one-line removal diagnostic and
  exit 1) and supports turning off and verifying the Console on Woods 2.1.x and 1.6.x.
  It shows the plan, asks before each edit, never deletes a file, never prints a token value and leaves the Index
  Server entry alone.
  It opens only Ruby configuration files and removes MCP client entries from plain JSON by key; every other change,
  the token always among them, is a manual step for the user.
  It removes an HTTP client entry only for the complete confirmed Console URL (scheme, host, port and exact configured
  path), keeping other applications' entries and asking about ambiguous or prefix paths.
