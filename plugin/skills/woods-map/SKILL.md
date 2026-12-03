---
name: woods-map
description: >-
  Install, configure, navigate, share deep links for, and diagnose Woods Map —
  the companion Rails Engine that renders a published Woods index in a browser
  (code with marginalia, request flows, lifecycles, schema/ERD, landscape
  structure, search, impact reports, and cross-process trails). Use whenever a
  user wants a visual UI over their Woods index, asks to mount or secure
  woods-map, wants shareable links into Woods Map from an investigation, or
  troubleshoots a Woods Map mount.
---

# Woods Map

Woods Map (`woods-map`) is a read-only Rails Engine over the same published
Woods index (`tmp/woods/`) that `woods-mcp` reads. It needs no live database
connection, no asset pipeline build step, and no embedding provider.

## Preflight

Record the installed gems and environment before proposing edits:

```bash
git status --short --branch
ruby --version
bundle exec rails --version
bundle info woods 2>/dev/null || true
bundle info woods-map 2>/dev/null || true
```

Check actual installed capabilities. `woods-map` `0.1.0` targets `woods ~> 2.2`
(for tokenized multi-word search, abstract ActiveRecord base classes,
`namespace_files`, and `metadata.dynamic_dispatch` hints); installing this
plugin does not install or upgrade either gem.

## 1. Install and mount (development)

```ruby
# Gemfile
gem "woods-map", "~> 0.1", group: :development

# config/routes.rb
mount WoodsMap::Engine => "/woods" if Rails.env.development? || ENV["WOODS_MAP"]
```

Ensure a published Woods index exists first (`bundle exec rake woods:extract`
and `woods:validate`), start Rails, and open `/woods`.

## 2. Configure remote access (fail-closed beyond loopback)

Without a remote access policy, Woods Map serves loopback requests with a
loopback `Host` only and returns `403` with zero index data to remote requests.
Never bypass the host/origin guard or expose an index publicly without auth.

Pick one or more explicit policies in `config/initializers/woods_map.rb`:

```ruby
WoodsMap.configure do |config|
  config.index_dir = Rails.root.join("tmp/woods")

  # Host app auth (Devise/Warden/SSO): runs before any credential check.
  config.authorize = ->(request) { request.env["warden"]&.user&.admin? }

  # Optional alternatives (set via env vars, never commit secrets):
  # config.basic_auth = ENV["WOODS_MAP_BASIC_AUTH"]
  # config.allowed_cidrs = ENV["WOODS_MAP_ALLOWED_CIDRS"]
  # config.allowed_origins = ["https://map.example.com"]
  # config.token = ENV["WOODS_MAP_TOKEN"]
  # config.require_token = true
end
```

When deploying behind a reverse proxy or non-loopback hostname, set
`config.allowed_origins` (or `WOODS_MAP_ALLOWED_ORIGINS`) and verify streaming
proxies do not buffer `/woods/guide/questions/*/stream` if the optional Guide
is enabled.

## 3. Optional RubyLLM Guide

The docked Guide panel is off by default and requires Ruby 3.2+ plus
`gem "ruby_llm", "~> 2.1"` in the host bundle. It talks read-only to the Woods
Index MCP server (`woods-mcp`). Require explicit user approval before enabling
`config.guide_enabled = true` or configuring provider credentials.

## 4. Deep links from agent investigations

When a host mounts Woods Map (default `/woods`), hand humans clickable deep
links alongside MCP evidence:

| Goal | URL shape |
|---|---|
| Unit code, marginalia, subclasses & triggers | `/woods/units/:type/*identifier` (e.g. `/woods/units/model/Order`) |
| Controller request flow | `/woods/units/controller/*identifier/passage?action_name=show` |
| Model / controller / job lifecycle | `/woods/units/:type/*identifier/lifecycle` |
| Schema & class diagram | `/woods/units/model/*identifier/schema` |
| Search (multi-word, paginated, type/namespace filter) | `/woods/search?q=reports+controller&in=name` |
| Structure, Base classes, Hotspots & Domains | `/woods/landscape` (`?group=namespace\|package\|cluster`) |
| Whole-database ERD | `/woods/erd` |
| Change reach (Impact) | `/woods/impact?focus=Order&depth=2&lens=tests` |
| Cross-process Trail | `/woods/trail?entry=OrdersController%23create` |
| Plain Mermaid / PR Markdown export | Append `.mmd` or `.md` to any diagram route |

## 5. Diagnose Woods Map issues

1. **Empty or missing index page:** verify `config.index_dir` matches
   `Woods.configuration.output_dir` and `bin/rails woods:validate` passes.
2. **403 Forbidden remotely:** confirm `config.authorize`, `basic_auth`,
   `allowed_cidrs` + `allowed_origins`, or `token` is set and `Host` matches
   `allowed_origins`.
3. **Stale generation banner (`Build differs`):** run `woods:incremental` or
   `woods:extract` (or start `woods:watch`). Every request pins one generation
   and reports `gen N` honestly.
4. **Missing 2.2 features (multi-word search, abstract AR bases, namespace
   base files, dynamic-dispatch notices):** confirm `bundle info woods` is
   `>= 2.2.0` and run one full `bin/rails woods:extract` to refresh the index.
5. **CSP or asset issues:** Woods Map serves its own vendored JS/CSS with a
   strict CSP (no inline `style=` attributes); check host middleware does not
   strip engine asset routes under `/woods/assets/`.

Canonical repo: [lost-in-the/woods-map](https://github.com/lost-in-the/woods-map).
