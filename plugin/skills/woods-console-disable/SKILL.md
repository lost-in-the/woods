---
name: woods-console-disable
description: >-
  Turn off the Woods Console MCP server on 1.6.x/2.1.x or clean up removed Console settings,
  mounts, and client entries on 2.2+. Use only when Console errors or legacy Console config exist;
  skip for healthy Index-only setups.
---

# Turn the Woods Console off

Woods 2.2.0 removed the Console MCP server.
On Woods 2.2.0 and later, follow
[Console removed](https://github.com/lost-in-the/woods/blob/main/docs/CONSOLE_REMOVED.md)
to clean up leftover settings, mounts, tokens and client entries; this skill's inventory and edit helpers still apply.
On Woods 2.1.x and 1.6.x, the Console still exists: do not enable it, and use this skill to turn it off and verify it.
The Index Server is unchanged and stays configured.

## Rules

- **Ask before every edit.** Show the file, the line or key and the change first; edit only after the user agrees.
- **Never delete a file.** Edit lines out, or move a file aside (`console.yml` to `console.yml.disabled`).
  The edit helper below removes only its own temporary file.
- **Never print a value.** Every command prints names and locations only: file, line number, key name.
  Use only the commands below, which follow that rule.
  Do not print the environment, a resolved Compose configuration or a configuration object.
- **What a file is decides what you may do with it.** See "File classes"; a secret check result never grants access.
- **Give the user a manual step for any edit that needs a file read.** See "Manual steps", then carry on.
- **Name keys, not values,** in the plan, the questions and the handoff.
- **Leave the Index Server alone.** Keep every `woods-mcp`, `woods-mcp-start` and `woods-mcp-http` entry as it is.
- **Touch only Console lines.** Do not reformat a file, reorder keys or change unrelated settings.
- Files outside the repository (user-level client configuration, `~/.woods/`) need the user's explicit go-ahead.

## File classes

Decide by what a file is, before you run anything on it.

**Open.** You may open and edit these, unless the secret check flags the file:

- Ruby configuration that sets Console options: `config/initializers/*.rb`, `config/application.rb`,
  `config/environments/*.rb`.
- Ruby under `app/` or `lib/` that mounts `Woods::Console`.

**Key only.** Never open or display these; list key names with the commands below.
Remove an entry from plain JSON by key with `woods_mcp_remove`; every other edit here is a manual step.

- MCP client JSON: `.mcp.json`, `.vscode/mcp.json`, `.cursor/mcp.json`, `~/.claude.json`,
  `.agents/mcp_config.json`, `~/.gemini/config/mcp_config.json`, and other client files.
  An entry can hold a token under its env or headers key.
- Client files in other formats (TOML such as `.codex/config.toml` or `.grok/config.toml`, YAML, JSON with comments).
- Compose files, Procfiles and scripts that start the Console.
- Env-file templates: `.env.example`, `.env.sample`, `.env.template`.
- Shell profiles, and `~/.woods/console.yml`.

**Never.** Never open, search or edit these; name the key the user should look for there.

- `.env` and every other `.env.*` file except the templates above.
- `config/credentials*`, `config/master.key`, `*.key`, `*.pem`.
- Anything under a `credentials`, `secrets` or `.secrets` directory.

The secret check can only add caution: a hit on an Open file makes its edit a manual step.
A clean check never moves a file to another class, and never makes a Key only or Never file safe to open.
The check matches common forms only, so a file it passes can still hold a credential.

## Manual steps

When an edit cannot be made without reading a file's contents, do not make it.
Give the user the precise step: the file, the line number or key path, and the key to remove or the setting to change.
Then go on with the rows you can make safely.

The token is always a manual step.
Name `WOODS_CONSOLE_MCP_TOKEN` and each file and line where the inventory found it.
Ask the user to remove it there, in every `.env` file and in the secret store, and then to rotate it.
Never open a place where it is set.

## Preflight

```bash
bundle info woods
git status --short --branch
```

Record the installed version: 1.6.x, 2.1.x, or 2.2.0 and later.
On Woods 2.2.0 and later, the Console is already removed; route cleanup through
[Console removed](https://github.com/lost-in-the/woods/blob/main/docs/CONSOLE_REMOVED.md)
using the same secret-safe inventory and edit rules below.
A few steps differ by line; see "Version differences".
Note whether Rails runs on the host or through Docker Compose; run the Rails commands below where Rails runs.
Record uncommitted changes, and do not edit over them without asking.

## 1. Find every place

Run these from the application root.
Each prints file names, line numbers and key names only, and skips every Never file.

```bash
# Never files: no search below reads them
woods_skip=(--exclude='.env*' --exclude='credentials*' --exclude='master.key' --exclude='*.key' --exclude='*.pem'
  --exclude-dir=credentials --exclude-dir=secrets --exclude-dir=.secrets)
# Switch, other Console options and hand-written Console code
grep -rnoE "console_mcp_[a-z_]+|console_embedded_read_tools|Woods::Console::[A-Za-z]+" "${woods_skip[@]}" \
  config lib app 2>/dev/null
# Processes and scripts that start the Console
grep -rnoE "woods:console|woods-console-mcp|exe/woods-console" "${woods_skip[@]}" \
  Procfile* bin script docker-compose*.y*ml compose*.y*ml .mcp.json 2>/dev/null
# Console environment variable names, in any tracked or untracked file
grep -rnoE "WOODS_CONSOLE_(MCP_TOKEN|CONFIG|UNSAFE_EVAL)|CODEBASE_CONSOLE_CONFIG" "${woods_skip[@]}" . \
  --exclude-dir=.git --exclude-dir=node_modules --exclude-dir=tmp --exclude-dir=log 2>/dev/null
# The same names in env-file templates
grep -HnoE "WOODS_CONSOLE_(MCP_TOKEN|CONFIG|UNSAFE_EVAL)|CODEBASE_CONSOLE_CONFIG" \
  .env.example .env.sample .env.template 2>/dev/null
# Whether the variables are set in this shell (run it where Rails runs, too)
[ -n "${WOODS_CONSOLE_MCP_TOKEN:-}" ] && echo "WOODS_CONSOLE_MCP_TOKEN is set"
[ -n "${WOODS_CONSOLE_CONFIG:-}" ] && echo "WOODS_CONSOLE_CONFIG is set"
[ -n "${WOODS_CONSOLE_UNSAFE_EVAL:-}" ] && echo "WOODS_CONSOLE_UNSAFE_EVAL is set"
```

List MCP client entries by name, kind and key names:

```bash
woods_mcp_entries() {
  jq -r --arg url "${CONSOLE_URL:-/mcp/console}" '
    def path: sub("[?#].*$"; "") | rtrimstr("/") | if . == "" then "/" else . end;
    def endpoint: (capture("^(?<s>[A-Za-z][A-Za-z0-9+.-]*)://(?<a>[^/?#]*)(?<p>.*)$") // {s: "", a: "", p: .}) as $u
      | ($u.s | ascii_downcase) as $s
      | ($u.a | sub("^.*@"; "") | ascii_downcase
        | capture("^(?<h>\\[[^\\]]*\\]|[^:]*)(:(?<n>[0-9]+))?$") // {h: ., n: null}) as $a
      | {path: ($u.p | path),
         origin: (if $s == "" then null else [$s, $a.h, ($a.n // {http: "80", https: "443"}[$s] // "")] end)};
    def want: $url | endpoint;
    def kind: ([.command // "", (.args // [])[]] | map(tostring) | join(" ")
        | [splits("[\\s\"\u0027;&|()]+")]) as $t
      | ([.url // empty] + ($t | map(select(test("^[A-Za-z][A-Za-z0-9+.-]*://")))) | map(endpoint)) as $u
      | if ($t | any(test("^(woods:console|(.*/)?woods-console-mcp|(.*/)?exe/woods-console)$")))
           or (want.origin != null and ($u | any(. == want))) then "console"
        elif ($t | any(test("woods-mcp"))) then "index"
        elif ($u | any(.path == want.path or (.path | test("console"; "i"))))
           or ($t | any(test("console"; "i"))) then "unclear"
        else "other" end;
    def rows($scope): to_entries[] | [$scope, .key, (.value | kind),
      "fields=" + (.value | keys | join(",")),
      "env=" + ((.value.env // {}) | keys | join(",")),
      "headers=" + ((.value.headers // {}) | keys | join(","))] | @tsv;
    (("mcpServers", "servers") as $m | .[$m] // {} | rows($m)),
    ((.projects // {}) | to_entries[] | .key as $p | (.value.mcpServers // {}) | rows("local " + $p))
  ' "$@"
}
woods_mcp_entries .mcp.json
```

Each row starts with the key that holds the entry (`mcpServers`, `servers`, or `local <project>`), then its name.
The kind decides what happens to the entry:

- `console`: a command word is a Console launcher (`woods:console`, `woods-console-mcp`, `exe/woods-console`),
  or a URL is the confirmed Console endpoint: the same scheme, host, port and path.
  Host case, a default port, a trailing slash and the query do not count.
  This is the entry to remove.
- `index`: the Index Server. It stays.
- `unclear`: the entry mentions a console or the Console path but is neither of the above.
  Examples: `/mcp/console-metrics`, the Console path on another host or port, and every URL at the Console path
  while no host is confirmed.
  The Console answers every path that starts with its own, and another application can serve the same path,
  so only the user can tell what such an entry is.
  Leave it untouched, and ask the user to confirm it; if it is the Console, its removal is a manual step.
- `other`: anything else, which may be the Index Server over HTTP. It stays.

Before you run it, ask the user for the Console URL of the application you are turning off, as clients reach it:
scheme, host, port and path, for example `http://localhost:3000/mcp/console`.
Set `CONSOLE_URL` to that URL; its path is `console_mcp_path` from `config/application.rb`, or `/mcp/console`.
If the user does not know the host, set `CONSOLE_URL` to the path alone: no URL entry is then `console`.
Entries can have any name (`woods-console`, `rails-console`, `codebase-console`), so trust the kind, not the name.

Ask the user which other clients they use, and run `woods_mcp_entries` on each file they name.
Claude Code keeps user and local scopes in `~/.claude.json`; other clients use files such as `.vscode/mcp.json`.
Do not list servers with Claude Code's own list or get subcommands: they print commands, URLs and environment values.

Outside the repository, with the user's go-ahead:

```bash
# The launcher file: presence and key names only
if [ -f ~/.woods/console.yml ]; then
  ruby -ryaml -e 'puts "console.yml keys: #{(YAML.safe_load_file(ARGV[0]) || {}).keys.join(",")}"' ~/.woods/console.yml
fi
# Console variable names in shell profiles
grep -noE "WOODS_CONSOLE_[A-Z_]+|CODEBASE_CONSOLE_CONFIG" ~/.zshrc ~/.bashrc ~/.bash_profile ~/.profile 2>/dev/null
```

### The secret check

Before opening an Open file, run this check on it.
It prints the file and line number of each line that may hold a credential, never the line itself.

```bash
woods_secret_lines() {
  awk '{ line = tolower($0) }
    (line ~ /(token|secret|password|passwd|api_key|apikey|private_key|authorization|bearer)[a-z_]*["\047]?[ \t]*(=>|=|:)[ \t]*["\047]?[^ \t$(]/ &&
     (line !~ /env(\.fetch|\[)/ || line ~ /env\.fetch\([^)]*,/)) || line ~ /:\/\/[^\/@ \t]+@/ {
      print FILENAME ":" FNR
    }' "$@"
}
woods_secret_lines config/initializers/woods.rb config/application.rb
```

A flagged file stays closed: its edit is a manual step, with the line numbers from the inventory.
Tell the user that a flagged line may hold a credential to rotate.
Run the check on Open files only; it changes nothing for Key only and Never files.

## 2. Show the plan and ask

Show one table before any edit, naming keys and lines, never values:

| Place | File and line or key | Change | By |
|---|---|---|---|
| Switch | `config/initializers/woods.rb:NN` | Remove `config.console_mcp_enabled = true`, or set it to `false` | Agent |
| Other Console options | same file | Optional: remove the `console_*` lines; inert once the switch is off | Agent |
| Hand-written Rack mount | `config/application.rb:NN` | Remove the `Woods::Console::RackMiddleware` line | Agent |
| Client entry, plain JSON | `.mcp.json`, key `mcpServers.<name>` | Remove the `console` entry, keep others | Agent |
| Client entry, other format | file, entry `<name>` | Remove the entry | User |
| Unclear client entry | file, key `mcpServers.<name>` | Leave it; the user confirms what it is | User |
| Client header | `.mcp.json`, key `mcpServers.<name>.headers.Authorization` | Goes with the entry; rotate the token | User rotates |
| Token (`WOODS_CONSOLE_MCP_TOKEN`) | each file and line found | Remove it there, in `.env` files and the secret store; rotate it | User |
| Launcher file | `~/.woods/console.yml` | Move aside to `console.yml.disabled` | Agent |
| Process | `Procfile.dev:NN`, Compose service `<name>` | Remove the entry that runs `woods:console` or `woods-console-mcp` | User |

An Agent row in a file the secret check flagged becomes a User row.
Then ask the user to approve the plan, or to pick the rows to apply.
Stop if they decline.

## 3. Make the edits

- Edit only the approved rows, one at a time.
- Open file: open it and edit the Console line.
- Remove only entries whose kind is `console`; never an `unclear`, `index` or `other` entry.
- Remove a Claude Code entry with `claude mcp remove <name> -s project` (or `-s local`, `-s user`); it prints no values.
- Remove an entry from another plain JSON client file by key, with the helper below.
  It names the file, the key path and the names left, never a value.
  It reruns the kind check itself, with the same `CONSOLE_URL`, and removes nothing that is not a `console` entry.
- Move `~/.woods/console.yml` aside with `mv`, without opening it.
- Every other row is a manual step (see "Manual steps"): Compose files, Procfiles, scripts, env-file templates,
  client files in other formats, and any file the secret check flagged.
- On Woods 2.1.x, keep the automatic Rails mount: with the switch off it passes every request through to Rails.
  Woods 2.2.0 removed the automatic mount.
- Leave Rails credentials, CI secrets and password managers to the user; say which key to remove there.
- To review an edit, rerun the inventory and use `git diff --stat`.
  Never show a diff of a Key only file.

```bash
# Usage: woods_mcp_remove FILE MAP NAME, for example: woods_mcp_remove .vscode/mcp.json servers rails-console
woods_mcp_remove() {
  local f=$1 m=$2 n=$3 tmp
  if [ -L "$f" ]; then echo "$f is a symbolic link: make this a manual step"; return 1; fi
  jq -e --arg m "$m" --arg n "$n" '(.[$m] // {}) | has($n)' "$f" > /dev/null 2>&1 \
    || { echo "$f has no entry $m.$n, or is not plain JSON: make this a manual step"; return 1; }
  woods_mcp_entries "$f" 2> /dev/null \
    | awk -F'\t' -v m="$m" -v n="$n" '$1 == m && $2 == n && $3 == "console" { ok = 1 } END { exit ok ? 0 : 1 }' \
    || { echo "$f: $m.$n is not a console entry: ask the user to confirm, make this a manual step"; return 1; }
  jq . "$f" 2> /dev/null | cmp -s - "$f" || [ "${WOODS_REFORMAT_OK:-}" = 1 ] \
    || { echo "$f: jq would reformat the whole file: ask the user"; return 1; }
  tmp=$(mktemp "$f.XXXXXX") && cp -p "$f" "$tmp" \
    && jq --arg m "$m" --arg n "$n" 'del(.[$m][$n])' "$f" > "$tmp" 2> /dev/null && mv "$tmp" "$f" \
    || { [ -n "$tmp" ] && rm -f "$tmp"; echo "$f: edit failed, file unchanged: make this a manual step"; return 1; }
  echo "$f: removed $m.$n; $m keeps: $(jq -r --arg m "$m" '.[$m] | keys | join(",")' "$f")"
}
```

`MAP` is the key that holds the entries: `mcpServers` in most clients, `servers` in `.vscode/mcp.json`.
Define `woods_mcp_entries` (step 1) first: the helper uses it.
For a symbolic link, a file that is not plain JSON, a missing entry, or an entry not of kind `console`,
the helper changes nothing.
The edit is then a manual step.
jq writes the whole file back, so the helper first checks that jq keeps its layout.
If it would not, ask the user whether a reformatted file is acceptable.
Run `WOODS_REFORMAT_OK=1 woods_mcp_remove ...` only after they agree; otherwise it is a manual step.

## 4. Restart and verify

Restart the Rails processes and the MCP client: Woods reads the switch at boot, and clients read their entries at start.
Then run, where Rails runs:

```bash
bin/rails runner 'p Woods.configuration.console_mcp_enabled'   # expect false or nil (nil on 2.2+)
bin/rake woods:console < /dev/null; echo "exit=$?"              # expect the line for your version and exit=1
```

On Woods 2.2.0 and later, the Console is removed: `bin/rake woods:console`, `exe/woods-console` and
`woods-console-mcp` print this one line on stderr without loading Rails, then `exit=1`:

```text
The Woods Console MCP server was removed in Woods 2.2.0. See docs/CONSOLE_REMOVED.md for the cleanup steps.
```

On Woods 2.1.x and 1.6.x, the rake check prints this one line, then `exit=1`:

```text
Woods Console MCP is disabled. Set Woods.configuration.console_mcp_enabled = true to enable. See docs/CONSOLE_MCP_SETUP.md for the full security posture.
```

`exit=0` on 2.1.x or 1.6.x means the Console started and is still on: go back to step 1.
For an HTTP setup, send a request with no token and check its status:

```bash
curl -s -o /dev/null -w '%{http_code}\n' -X POST http://localhost:3000/mcp/console
```

`401` means the Console is still mounted and on; with it off (or removed on 2.2+) the request reaches the application
(usually `404`).
Rerun the inventory: it should report no `console` entry and no `console_mcp_enabled` line.
Finally call `woods_status` through the client to confirm the Index Server still answers.

## Version differences

- **2.2.0 and later:** the Console MCP server is removed; see
  [Console removed](https://github.com/lost-in-the/woods/blob/main/docs/CONSOLE_REMOVED.md).
  Setting `console_mcp_enabled` or `console_embedded_read_tools` to a true value, or mounting
  `Woods::Console::RackMiddleware`, raises `Woods::ConfigurationError` with the removal line at boot.
  Every other former `console_*` setting is accepted, ignored and reads as `nil`.
  `bin/rake woods:console`, `exe/woods-console` and `woods-console-mcp` print the one-line removal diagnostic on
  stderr and exit `1` without loading Rails.
- **2.1.x:** same keys and steps; the rake check prints only the disabled line above and exits `1`.
  The automatic HTTP mount passes requests through to Rails once the switch is off.
- **1.6.x:** there is no `console_mcp_http_enabled`.
  The automatic HTTP mount exists only while the switch is on at boot.
  A hand-written `Woods::Console::RackMiddleware` mount answers `410` with `woods_console_disabled`, meaning off.
  The `woods-console-mcp` launcher does not load the application's initializer and always reports "disabled".
  Use the rake check instead.
  Older 1.6 guides name `CODEBASE_CONSOLE_CONFIG`; 1.6.4 reads only `WOODS_CONSOLE_CONFIG`, so look for both.

## Handoff

Report each place found by file, line and key, what changed, and what the user still has to do.
The report holds file paths, line numbers and key names only, never a value or a line's contents.
The user's part covers every manual step: the token, secret stores, flagged files and other machines.
Include the check results and the `woods_status` call.

Canonical guides:
[Console removed](https://github.com/lost-in-the/woods/blob/main/docs/CONSOLE_REMOVED.md) (Woods 2.2.0 and later) and
[Turning the Console off](https://github.com/lost-in-the/woods/blob/main/docs/CONSOLE_MCP_SETUP.md#turning-the-console-off)
(Woods 2.1.x and 1.6.x).
