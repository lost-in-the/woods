# Woods Map: Remote Auth, Optional Guide & Troubleshooting

## 1. Remote access (fail-closed beyond loopback)

Without a remote access policy, Woods Map serves loopback requests with a loopback `Host` only
and returns `403` with zero index data remotely. Never bypass the host/origin guard or expose an
index publicly without auth.

Guard the initializer with `if defined?(WoodsMap)` so bundles excluding `:development` still boot:

```ruby
# config/initializers/woods_map.rb
if defined?(WoodsMap)
  WoodsMap.configure do |config|
    config.index_dir = Rails.root.join("tmp/woods")

    # Host app auth (Devise/Warden/SSO): runs before any credential check.
    config.authorize = ->(request) { request.env["warden"]&.user&.admin? }

    # Optional alternatives (never commit secrets):
    # config.basic_auth = ENV["WOODS_MAP_BASIC_AUTH"]
    # config.allowed_cidrs = ENV.fetch("WOODS_MAP_ALLOWED_CIDRS", "").split(",")
    # config.allowed_origins = ["https://map.example.com"]
    # config.token = ENV["WOODS_MAP_TOKEN"]
    # config.require_token = true
  end
end
```

Policy combination rules (fail-closed):
- `config.authorize` runs on every request (including loopback development) and can deny with
  `403`. When `token`, `basic_auth`, and `require_token` are all unset, a truthy result admits
  non-loopback requests; when `token` or `basic_auth` is also set, **both** checks must pass.
- `config.require_token = true` disables HTTP Basic auth and refuses every request if
  `config.token` is blank.
- `config.allowed_cidrs` takes an Array (or set `WOODS_MAP_ALLOWED_CIDRS` in the environment so
  Woods Map splits comma-separated CIDRs itself; never assign a raw comma-separated string).
- Behind a reverse proxy or non-loopback hostname, set `config.allowed_origins`
  (`WOODS_MAP_ALLOWED_ORIGINS`) and `config.public_url` (`WOODS_MAP_PUBLIC_URL`) so exported URLs
  use the external origin; disable proxy response buffering on `/woods/guide/questions/*/stream`
  if the optional Guide is enabled.

## 2. Optional RubyLLM Guide

The docked Guide panel is off by default and requires Ruby 3.2+ plus `gem "ruby_llm", "~> 2.1"`
in the host bundle. It queries `woods-mcp` read-only. Obtain explicit user approval before
enabling `config.guide_enabled = true` or configuring provider credentials.

## 3. Troubleshooting Woods Map

1. **Empty or missing index page:** verify `config.index_dir` matches
   `Woods.configuration.output_dir` and `bin/rails woods:validate` passes.
2. **403 Forbidden remotely:** confirm `config.authorize`, `basic_auth`,
   `allowed_cidrs` + `allowed_origins`, or `token` is set; for credential-free CIDR access or
   state-changing requests, verify `Host` / `Origin` matches `allowed_origins`.
3. **Freshness or `Build differs` banner:** a stale-working-tree banner clears after
   `woods:incremental` / `woods:extract` (or `woods:watch`). A `Build differs` banner means the
   index was written by a different Woods version or build — re-extract with the installed Woods
   build to clear it.
4. **Missing 2.2 features** (multi-word search, abstract AR bases, namespace base files,
   dynamic-dispatch notices): confirm `bundle info woods` is `>= 2.2.0` (`< 2.3.0.a` for
   `woods-map 0.1.0`) and run one full `bin/rails woods:extract`.
5. **CSP or asset issues:** Woods Map serves vendored JS/CSS under a strict CSP (no inline
   `style=` attributes); confirm host middleware does not strip `/woods/assets/`.
