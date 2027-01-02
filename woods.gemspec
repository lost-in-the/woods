# frozen_string_literal: true

require_relative 'lib/woods/version'

Gem::Specification.new do |spec|
  spec.name          = 'woods'
  spec.version       = Woods::VERSION
  spec.authors       = ['Leah Armstrong']
  spec.email         = ['info@leah.wtf']

  spec.summary       = 'Rails codebase extraction and indexing for AI-assisted development'
  spec.description   = <<~DESC
    Woods extracts structured data from Rails applications for use in
    AI-assisted development tooling. It provides version-specific context by
    running inside Rails to leverage runtime introspection, inlining concerns,
    mapping routes to controllers, and indexing the exact Rails/gem source
    versions in use.
  DESC
  spec.homepage      = 'https://github.com/lost-in-the/woods'
  spec.license       = 'MIT'

  spec.required_ruby_version = '>= 3.0.0'

  # `main` carries X.Y.Z.alpha between releases, and that tree is never tagged,
  # so an alpha's metadata URIs point at the branch. Every releasable version
  # (betaN, rcN, final) is tagged v<VERSION> and pins its URIs to that tag.
  release_ref = spec.version.to_s.end_with?('.alpha') ? 'main' : "v#{spec.version}"
  spec.metadata['homepage_uri'] = spec.homepage
  spec.metadata['source_code_uri'] = "#{spec.homepage}/tree/#{release_ref}"
  spec.metadata['changelog_uri'] = "#{spec.homepage}/blob/#{release_ref}/CHANGELOG.md"
  spec.metadata['bug_tracker_uri'] = "#{spec.homepage}/issues"
  spec.metadata['documentation_uri'] = "#{spec.homepage}/tree/#{release_ref}/docs"
  spec.metadata['rubygems_mfa_required'] = 'true'

  # Specify which files should be added to the gem
  #
  # Two families of maintainer-only machinery are excluded. `lib/woods/release_v2/**`
  # and `lib/tasks/release_v2.rake` are the audit ledger's own tooling
  # (findings.json, surface inventory); `lib/woods/release/**` and
  # `lib/tasks/release.rake` are the release flow's (release:prepare,
  # release:reopen). Both only ever run from a source checkout of this
  # repository, so repo CI runs them straight from source (for example
  # `release_v2:verify_surface_inventory`), unaffected by packaging exclusion.
  # `docs/design`, `docs/security`,
  # `docs/self-analysis`, and `docs/backlog.json`
  # are process/planning artifacts, not user-facing reference docs — excluded so
  # the packaged gem ships the same `docs/*.md` a user reads on GitHub, not the
  # audit trail that produced them.
  spec.files = Dir[
    'lib/**/*',
    'exe/*',
    'docs/*.md',
    'plugin/**/*',
    'plugin/.claude-plugin/plugin.json',
    'assets/woods-wordmark-white-with-bg.png',
    'LICENSE.txt',
    'README.md',
    'CHANGELOG.md',
    'CONTRIBUTING.md',
    'CODE_OF_CONDUCT.md',
    'SECURITY.md'
  ] - (
    Dir['lib/tasks/release_v2.rake'] +
    Dir['lib/woods/release_v2', 'lib/woods/release_v2/**/*'] +
    Dir['lib/tasks/release.rake'] +
    Dir['lib/woods/release', 'lib/woods/release/**/*']
  )
  spec.bindir = 'exe'
  spec.executables = %w[woods-watch woods-mcp woods-mcp-start woods-console-mcp woods-console
                        woods-mcp-http woods-agent-config woods-extract woods-hook-context]
  spec.require_paths = ['lib']

  # Runtime dependencies
  # Retain the >= 1.2 floor while temporarily capping < 1.14: mcp 1.14 adds
  # native tasks/get, tasks/update, and tasks/cancel dispatch before
  # define_custom_method, bypassing Woods's durable Tasks extension and
  # dereferencing a nil native task_manager. Lift once native dispatch
  # integration is independently validated.
  spec.add_dependency 'mcp', '>= 1.2', '< 1.14'
  # Railties reaches Crass through Action View's HTML sanitizer. Keep the
  # resolver above the CSS-tokenization security fix even when a host lockfile
  # already contains an older otherwise-compatible 1.0.x release.
  spec.add_dependency 'crass', '>= 1.0.8', '< 2'
  # Not used by Woods directly. mcp requires json_schemer, which cannot load under
  # regexp_parser 2.13.2: that release made Regexp::Syntax::Base.implements private.
  # The floor is json_schemer's own. Remove this line once either gem fixes it.
  spec.add_dependency 'regexp_parser', '>= 2.0', '!= 2.13.2'
  # Older supported Active Support encoders pass quirks_mode, removed in JSON 3.
  spec.add_dependency 'json', '>= 2.21.2', '< 3'
  spec.add_dependency 'msgpack', '>= 1.8.7', '< 2'
  # `prism` ships in stdlib on Ruby 3.3+; the gem fills the gap for 3.0–3.2.
  # Woods::Ast::Parser auto-detects Prism vs the parser gem — this dep
  # guarantees the Prism path on the lower Ruby range so parsing stays
  # consistent across the support matrix.
  spec.add_dependency 'prism', '~> 1.4'
  # Floor is Rails 6.0: Woods runs cleanly on the 6.0 series (extraction + index
  # MCP serving). The only 6.1-introduced APIs touched (connection_db_config,
  # has_many_inversing) are respond_to?-guarded and degrade on 6.0. The Rails
  # version matrix in CI gates this floor. See #135 / #136.
  spec.add_dependency 'railties', '>= 6.0', '< 9'
end
