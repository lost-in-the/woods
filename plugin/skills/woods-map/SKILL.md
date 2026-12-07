---
name: woods-map
description: >-
  Install, mount, secure, navigate, share deep links for, or troubleshoot Woods Map — the
  companion read-only Rails Engine over a published Woods index. Use only when working with
  Woods Map or sharing browser links into it; skip when Woods Map is not requested or mounted.
---

# Woods Map

Woods Map (`woods-map`) is a read-only Rails Engine over the same published Woods index
(`tmp/woods/`) that `woods-mcp` reads. It needs no live database connection, asset build step, or
embedding provider.

## Preflight

Run these read-only checks directly without asking approval before proposing edits:

```bash
git status --short --branch
ruby --version
bundle exec rails --version
bundle info woods 2>/dev/null || true
bundle info woods-map 2>/dev/null || true
```

Check compatibility before acting:
- **Missing `woods-map`:** add it only when asked; installing this plugin never updates gems.
- **Woods version constraint:** `woods-map 0.1.0` requires stable Woods `>= 2.2.0, < 2.3.0.a`
  (excludes `2.1.x`, `2.2.0.alpha`, and `2.3.0.alpha`). Stop and upgrade Woods first if outside
  that range.
- **Prerelease or Git checkouts:** pin the exact prerelease or Git/path source rather than `~>`.

## 1. Install and mount (development)

```ruby
# Gemfile (move outside :development if mounting in staging/production)
gem "woods-map", "~> 0.1", group: :development

# config/routes.rb
if defined?(WoodsMap::Engine) && (Rails.env.development? || ENV["WOODS_MAP"] == "1")
  mount WoodsMap::Engine => "/woods"
end
```

Confirm a published index exists (`bin/rails woods:extract` and `bin/rails woods:validate`), start
Rails, and open `/woods`. Beyond loopback, Woods Map fails closed with `403` and zero index data
until a remote access policy is configured.

## 2. Deep links from agent investigations

When Woods Map is mounted (default `/woods`), pair clickable links with MCP findings and record
the served MCP generation number. Unit and Impact links open the current generation; Trail links
accept `?gen=N` to pin a retained generation. Note that `.mmd`/`.md` exports ignore `?token=`
query exchange (use Bearer, session cookie, Basic auth, `authorize`, or loopback).

| Goal | URL shape |
|---|---|
| Unit code, marginalia, subclasses & triggers | `/woods/units/:type/*identifier` |
| Controller request flow | `/woods/units/controller/*identifier/passage?action_name=show` |
| Model / controller / job lifecycle | `/woods/units/:type/*identifier/lifecycle` |
| Schema & class diagram | `/woods/units/model/*identifier/schema` |
| Search (multi-word, paginated, namespace groups) | `/woods/search?q=reports+controller&in=name` |
| Structure, Base classes, Hotspots & Domains | `/woods/landscape` (`?group=namespace\|package\|cluster`) |
| Whole-database ERD | `/woods/erd` |
| Change reach (Impact) | `/woods/impact?focus=Order&depth=2&lens=tests` |
| Cross-process Trail (generation-pinnable) | `/woods/trail?entry=OrdersController%23create&gen=N` |
| Plain Mermaid / PR Markdown export | Registered `.mmd`/`.md` routes (e.g. `/woods/erd.mmd?chunk=2`) |

## On-demand reference

Read [references/remote-auth-and-guide.md](references/remote-auth-and-guide.md) only when:
- configuring non-loopback / staging / reverse-proxy access (`authorize`, `basic_auth`,
  `allowed_cidrs`, `allowed_origins`, `token`, `public_url`),
- enabling the optional RubyLLM Guide panel (requires explicit user approval and Ruby 3.2+), or
- diagnosing Woods Map 403s, empty index pages, `Build differs` banners, or CSP/asset issues.

Canonical repo: [lost-in-the/woods-map](https://github.com/lost-in-the/woods-map).
