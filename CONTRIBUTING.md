# Contributing to Woods

<!-- release-state:contributing-intro -->
Woods welcomes bug fixes, extractor coverage, storage and retrieval improvements, MCP compatibility work, documentation, and focused performance changes. This guide covers the shared contribution contract. Coding agents working from a source checkout should also read the repository's [AGENTS.md](https://github.com/lost-in-the/woods/blob/main/AGENTS.md).
<!-- release-state:end -->

## Choose the right channel

- **Bug:** use the Bug Report form with your installed Woods version/commit and install method,
  OS/version/architecture, Ruby/Rails versions and database adapter/version, sanitized relevant configuration and
  transport, minimal reproducer, expected vs. actual results, and sanitized logs (`None` is fine when there are none).
- **Feature:** use the Feature Request form to describe the problem and use case, or start in
  [Ideas & Feature Discussion](https://github.com/lost-in-the/woods/discussions/categories/ideas).
- **Security issue:** do not open a public issue.
  Report privately through
  [GitHub Private Vulnerability Reporting](https://github.com/lost-in-the/woods/security/advisories/new)
  and follow [SECURITY.md](SECURITY.md).
- **Question:** ask in
  [Questions & Help](https://github.com/lost-in-the/woods/discussions/categories/q-a) instead of opening an issue.
- **Documentation gap:** open an issue pointing to the unclear page or workflow, or send a small docs fix PR.

Search existing issues, discussions, and pull requests first.
A minimal reproducer in a small Rails app is more useful than a large application dump.
Never attach secrets or production data.

### Scope agreement before opening a pull request

- **Get maintainer scope agreement first for nontrivial work:** before implementing a nontrivial feature or
  architecture change, agree on scope with a maintainer in a public GitHub issue or discussion.
  Small typo and documentation fixes do not need prior approval.
- **One problem per pull request:** keep each PR focused on a single problem.
  Do not bundle unrelated cleanup, reformatting, or opportunistic refactors.
- **Public GitHub links only:** link only public GitHub issues or discussions for scope context.

### Work tracking

[GitHub issues](https://github.com/lost-in-the/woods/issues) own active work,
acceptance criteria and resolution evidence. Projects organize those issues.
Use `release-gate` for required work on the next combined candidate,
`post-release` for deferred work, and `needs-decision` for maintainer choices.
Recommended cleanup may share a release milestone without being a blocker.

The old `docs/backlog.json` queue is retired. `.Codex/backlog-archive.json`
preserves every B-ID, completed record, approved decision and issue migration
link. `tracked-on-github` is a migration state, and `not-planned` records a
declined proposal; neither claims a bug was fixed. The original v2 snapshot lives at
`.Codex/release-v2/backlog-archive.json`; its statuses are historical. New work
belongs in issues rather than another local JSON queue. Preserve evidence when
closing an issue, and distinguish fixed defects from declined proposals.

## Development setup

Prerequisites are Git, Ruby 3.0 or later, and a Bundler version compatible with that Ruby. The repository tests several Ruby versions and intentionally does not pin one local version; select a supported Ruby with your normal version manager, then confirm `ruby --version` and `bundle --version`. `bin/setup` installs the bundle but does not install or select Ruby.

```bash
git clone https://github.com/lost-in-the/woods.git
cd woods
bin/setup
bin/rake spec
bin/rubocop
```

`Gemfile.lock` is gitignored, so a fresh worktree (as opposed to a clone) needs it copied in from an existing checkout before running any `bin/*` command.

Create a branch from current `main`. Keep each pull request to one logical change and preserve unrelated formatting and refactors for separate work.

`main` is the development branch: it holds work for the next release and can run ahead of the latest published gem. Releases are cut from version tags by the guarded workflow in the [release section below](#release-flow); documentation matching a published gem lives on that release's tag.

## Understand the repository

| Path | Responsibility |
|---|---|
| `lib/woods/extractor.rb`, `lib/woods/extractors/` | Runtime Rails extraction pipeline and extractors |
| `lib/woods/mcp/` | Read-only Index MCP server and protocol behavior |
| `lib/woods/storage/`, `lib/woods/embedding/`, `lib/woods/retrieval/` | Persistence, vectors, and semantic retrieval |
| `lib/tasks/` | Rails/Rake operational interface |
| `spec/` | Unit, contract, and opt-in integration specs |
| `spec/dummy/` | Booted Rails fixture application |
| `docs/` | User, agent, operational, and reference documentation |
| `plugin/skills/` | Seven distributed Woods skills (setup/upgrade, MCP config, Woods Map, investigation, agent enablement, diagnosis, Console cleanup) |

<!-- release-state:contributing-architecture -->
Read [CLAUDE.md](https://github.com/lost-in-the/woods/blob/main/CLAUDE.md) for architecture and implementation gotchas before changing runtime behavior.
<!-- release-state:end -->

### Agent orientation and static self-map

When investigating Woods itself, run `bin/rake woods:self_docs`, then open the
printed directory's `START_HERE.md`. Use `bin/rake "woods:self_impact[path/to/file.rb]"`
for generation-bound candidate relationships and suggested specs. Both refresh
the normal static self-map without booting Rails or starting MCP.

Read [Development context](docs/SELF_CONTEXT.md) for output locations, explicit
baseline selection for deletions, coverage states, budgets and freshness limits.
Generated guides stay in ignored tmp. Follow the validation policy below even
when a static query suggests no tests. These tools do not establish runtime Rails
behavior or executed test coverage.

## Make the change

1. Reproduce a bug or define the expected behavior.
2. Add or update the smallest test that can fail for the behavior.
3. Make the targeted implementation change.
4. Run the narrow test, then the relevant broader suite.
5. Update the canonical documentation, plugin skill, and changelog when the public contract changes.
6. Review the complete diff before opening a pull request.

Woods extracts Rails behavior through a booted runtime. Features that depend on routes, Active Record reflections, descendants, or framework internals must use runtime introspection. Unit tests may isolate collaborators, but version-sensitive behavior also needs the booted-app lane.

## Validate in proportion to the change

Start with the smallest command that exercises your work:

```bash
# One spec file
bin/rspec spec/path/to/spec.rb

# Unit/contract suite (booted-app and live-backend lanes excluded)
bin/rake spec

# The same suite as four parallel processes, as CI runs it
# (WOODS_PARALLEL_PROCESSES changes the count; failures land in tmp/parallel/test_results.json)
bundle exec ruby script/parallel-rspec

# Style
bin/rubocop

# Line length of the Markdown, YAML and shell lines this branch adds
script/check-line-length
```

### Line length

Lines stay within 120 columns, so a pull-request diff reads without scrolling.

- **Ruby:** RuboCop's `Layout/LineLength` enforces it everywhere.
  Split a long string with a trailing backslash between adjacent literals, break a method chain before the dot,
  and put keyword arguments one per line once a call no longer fits.
- **Markdown:** write prose one sentence per line.
  An edit then changes one sentence in the diff, and the rendered page is the same.
  Tables, headings, code blocks and lines that are long only because of a link are exempt.
- **Changelog entry files:** start with `- ` and indent each continuation line by two spaces.
- **YAML and shell:** 120 columns. JSON has no limit.

`script/check-line-length` reads only the lines a branch adds, so existing long lines do not fail it.
Do not reflow lines you are not otherwise changing.
A commit that only reflows a file is listed in `.git-blame-ignore-revs` once it is on `main`.

Before requesting review, run the specs your change reaches and the style check, and say in the PR what you ran. Hosted CI runs the whole suite on every draft PR; run it yourself (`script/parallel-rspec`, about 4 minutes) when a cross-cutting change cannot be judged otherwise. `script/ci-local` ([Before you push](#before-you-push)) is an optional preflight of the hosted gates, not a requirement for every push.

Coverage from the default process excludes opt-in Rails, installed-artifact, and live-backend lanes. Report their results separately; a low percentage for subprocess-driven tasks does not establish that they are untested. CI enforces a 90% aggregate line floor and measures branches, but does not enforce a branch floor. The line gate was calibrated against local and CI default-suite results on 2026-09-18; it does not establish per-file coverage or coverage across the opt-in lanes. Add behavior-based regressions and real optional-gem fixtures for changed extraction paths before proposing higher thresholds.

### Pending examples in CI

CI fails when a running example becomes unexpectedly pending, including `skip`,
`xit`, and pending metadata. `spec/support/pending_policy.rb` records the exact
file, full description, reason, and unavailable capability for each reviewed
exception.
Four coverage collation examples skip only below Ruby 3.3 because SimpleCov 1.3.3 requires Ruby 3.3 or later.
Other exceptions include the two optional tiktoken benchmarks, Ruby-before-3.2 regexp-timeout examples, one
procfs example, and three filesystem-permission examples when running as root.
The Linux CI unit jobs run the real procfs identity example as an unprivileged
user, so the procfs and root exceptions normally apply only to other environments.
Opt-in suites excluded by their documented environment gates are not pending
examples. Focused runs do not need to include every reviewed exception.

Adding a new skip requires review of both its exact entry and capability check;
matching an existing reason alone is insufficient. Local runs retain normal
RSpec pending behavior. Exercise the policy and matrix consistency checks with
`CI=true bin/rspec spec/ci`.

### Rails version matrix

The gem supports Ruby 3.0 or later and Rails 6.0 through 8.x. CI separates fast unit coverage from real Rails boots:

- the base test job runs unit specs across supported Ruby versions;
- the `rails-matrix` job boots `spec/dummy` and performs extraction for each supported Rails line using `gemfiles/rails_*.gemfile`.

A pull request runs only the rows of Ruby and Rails lines that still receive security releases.
It skips unit specs on Ruby 3.0, 3.1 and 3.2, and booted extraction on Rails 6.0, 6.1, 7.0 and 7.1.
Those checks keep their usual names and finish green in seconds without running a test; never cite them as coverage.
The check `Not run on this PR: Ruby 3.0-3.2 units, Rails 6.0-7.1 booted (label full-matrix to run)` lists them.
`main` and version tags run every row.
To run every row on a pull request, add the `full-matrix` label.
Adding it dispatches CI on the branch at full depth (`.github/workflows/full-matrix.yml`).
Later pushes to the labeled pull request run every row at smoke depth.
A pull request from a fork gets no dispatch, only the later pushes.
The `CI gate` check needs every other CI job and fails when any of them fails or is cancelled.

Run one Rails row locally:

```bash
BUNDLE_GEMFILE=gemfiles/rails_7.2.gemfile bundle install
WOODS_RUN_BOOTED_APP=1 BUNDLE_GEMFILE=gemfiles/rails_7.2.gemfile \
  bin/rspec spec/integration/booted_extraction_spec.rb
```

Every booted file boots its own Rails application, so files run one per
process. `script/parallel-booted` runs several of those processes at a time
(one per core by default, `--jobs N` otherwise) and is what the CI
`rails-matrix` job runs; give it the files, or the incremental-equivalence
harness, which it splits by top-level group and by `WOODS_DIFF_SEEDS` seed:

```bash
WOODS_RUN_BOOTED_APP=1 BUNDLE_GEMFILE=gemfiles/rails_7.2.gemfile \
  bundle exec ruby script/parallel-booted --list spec/integration/incremental_equivalence_spec.rb
```

The unit suite evaluates every hand-maintained Rails gemfile and checks its
Appraisal requirements, old-Rails compatibility pins, and CI matrix membership.
This detects configuration drift; it does not replace the booted rows.

### Exact runtime dependency floors

The separate `minimum-dependencies` CI job runs on Ruby 3.0 with Bundler 2.5.23:

```bash
gem install bundler -v 2.5.23
ruby script/test-minimum-dependencies
```

Run outside `bundle exec`. The harness builds and installs the candidate gem,
resolves `gemfiles/minimum_runtime.gemfile` independently of the development
bundle, and verifies every loaded Woods library comes from that installed gem.
All six direct runtime dependencies are pinned to their advertised gemspec
floors. Transitive dependencies are compatible solver selections, **not** a
claim that every transitive version is minimal. CI retains the full resolved
version/platform list, lockfile, candidate gem and SHA-256 under the
`minimum-runtime-dependencies` artifact; local output defaults to
`tmp/minimum-dependencies/`.

The probe exercises lexical retrieval and typed lookup over a synthetic published
index, MCP SDK dispatch, Prism parsing, and MessagePack snapshots. It also boots
an actual Rails 6.0.0 API-style app, loads Woods tasks, and checks the real Rails
middleware stack for the removed Console's refusal, authorized requests, missing
and incorrect token refusal, and forbidden origins. Static serving is explicitly
disabled: Rails 6.0.0's own Static middleware predates Ruby 3 keyword forwarding.
This is a bounded Woods runtime-floor contract, not evidence that arbitrary
Rails 6.0.0 applications boot on Ruby 3. The booted Rails matrix uses compatible
patch releases and covers full extraction; optional storage/provider
combinations remain in their separate lanes.

The exact-floor job is required by release CI validation. Changing a runtime
lower bound requires updating its explicit pin and retaining a successful
installed-artifact run, rather than silently advancing a pin to make CI pass.

When adding a Rails line, update `Appraisals`, the corresponding hand-maintained gemfile, and `.github/workflows/ci.yml`. For Rails below 7.1, copy an existing 6.x gemfile so its sqlite3 and concurrent-ruby compatibility pins are preserved.

### Live storage and SQL dialects

The opt-in `live-backends` lane verifies behavior against PostgreSQL/pgvector and Qdrant that doubles cannot prove, including batch conflicts, delete addressing, filter translation, and extension setup.

```bash
BUNDLE_GEMFILE=gemfiles/live_backends.gemfile bundle install
WOODS_RUN_LIVE_BACKENDS=1 BUNDLE_GEMFILE=gemfiles/live_backends.gemfile \
  bin/rspec spec/integration/live_backends_spec.rb spec/integration/solid_cache_compatibility_spec.rb
```

The lane expects reachable PostgreSQL/pgvector, MySQL, and Qdrant services.
Configure endpoints with `WOODS_PG_URL`, `WOODS_MYSQL_URL`, and `WOODS_QDRANT_URL`.
New adapter behavior that depends on a real server belongs in this lane.

### Solid Cache session compatibility

The live-backend job runs `spec/integration/solid_cache_compatibility_spec.rb`
against SQLite, PostgreSQL, and MySQL. MySQL coverage asserts that the adapter
has no insert `RETURNING`, checks actual insert ownership (including same-value
conflicts), exercises concurrent ownership, expiry, conditional deletion, and
session clear/epoch recovery. A separate case strips only insert-result metadata
to exercise the older Rails read-back fallback against real MySQL rows.

Solid Cache coordination depends on private APIs. Before declaring a newly
resolved `solid_cache` version supported:

1. Record the exact Ruby, Active Record, Solid Cache, and database versions.
2. Run the complete compatibility file against disposable PostgreSQL and MySQL
   databases, with `WOODS_RUN_LIVE_BACKENDS=1`,
   `BUNDLE_GEMFILE=gemfiles/live_backends.gemfile`, `WOODS_PG_URL`, and
   `WOODS_MYSQL_URL` set. The suite recreates `solid_cache_entries`; never point
   it at an application cache database.
3. Require every example to pass, including SQLite local-cache bypass, TTL,
   sharding, missing-private-API errors, and the MySQL ownership cases. Attach
   the versions and results to the PR; a passing double-based unit suite is
   insufficient.

The live gemfile resolves `solid_cache ~> 1.0`; this is a dependency selection
range, not evidence that every version in it has been tested. The baseline
validated for #228 is Ruby 4.0.6, Solid Cache 1.0.10, Active Record 8.1.3.1,
SQLite 3.53.2, PostgreSQL 16.15, and MySQL 26.7.0.
Accepted crash/eviction limits are documented in the
[configuration reference](docs/CONFIGURATION_REFERENCE.md#solid-cache-session-retention-and-compatibility).

## Before you push

`script/ci-local` runs a fast local preflight over selected CI gates. Before running gates it reports the actual Ruby engine/release/revision and executable hash, RubyGems, Bundler, effective lock path/hash, selected gem versions/platforms, dependency inputs, and Woods source binding. It stops at the first failing command and prints durations. Without a named reference, hosted drift is unknown.

```bash
script/ci-local                 # lint, unit with coverage, booted Rails rows
script/ci-local --skip-booted   # quick run
script/ci-local --only booted   # after an extraction change
script/ci-local --only c-locale # POSIX artifact-reader specs under LC_ALL=C
script/ci-local --only release  # release_v2, packaged gem smoke, and release:preflight
script/ci-local --full          # booted rows at 60 operations, seeds 1,2,3
script/ci-local --hosted-pr     # PR rows only: Ruby 4.0 / Rails 8.1 at smoke depth
script/ci-local --check         # environment checks only; no gates or provisioning
script/ci-local --only booted --match incremental_equivalence   # one booted step
```

- **lint:** surface inventory, RuboCop, `script/check-line-length origin/main`,
  self-map accuracy (`WOODS_RUN_SELF_MAP=1`), and `actionlint` (when runnable on `PATH`) on Ruby 3.3.
- **unit:** the retrieval-quality gate, then `script/parallel-rspec` with coverage on Ruby 3.3.
- **booted:** the `rails-matrix` specs parsed directly from `.github/workflows/ci.yml` for Ruby 4.0 / Rails 8.1
  and Ruby 3.0 / Rails 6.0, delegated to `script/parallel-booted`.
- **c-locale:** `LC_ALL=C LANG=C` over the exact POSIX artifact-reader specs parsed from `.github/workflows/ci.yml`.
- **release:** `spec/release_v2`, `WOODS_RUN_PACKAGE_INSTALL=1 spec/integration/packaged_gem_spec.rb`,
  and `bin/rake release:preflight` when `gh` is authenticated.
- **omitted:** other Ruby/Rails rows, Rails 7.2 fixture bundles, minimum dependencies, live backends,
  MCP transport/Inspector, security and other hosted jobs.
  A filtered `--match` run also omits the other booted steps.

One-time setup (the host base Gemfile has no Rails, so the booted rows need their own gemfiles and Rubies):

```bash
mise install ruby@3.3 ruby@4.0
MISE_RUBY_COMPILE=1 RUBY_CFLAGS="-O3 -std=gnu17" mise install ruby@3.0   # no precompiled 3.0; -std=gnu17 is for GCC 15
script/ci-local --setup
```

Bundles install under `${WOODS_CI_LOCAL_BUNDLE:-~/.cache/woods-ci-local/bundle}`.
Mise locates installed Rubies; commands then use absolute Ruby/Bundler paths and a controlled child environment.
The runner does not edit global mise or Bundler settings.
Fast mode allows working changes and uses the complete current checkout.
Its lint and unit gates deliberately share the base Gemfile's default Puma declaration (`>= 6.0, != 8.1.0`),
allowing one frozen development lock.
Hosted unit CI declares `~> 8.0, != 8.1.0`; matching that row requires its separate reference bundle.

`--setup` provisions the selected fast-mode bundles, then checks them without running test gates. With no selection flags it provisions all three Gemfiles. Existing locks remain frozen and their bytes are checked after commands; an absent native lock may be resolved locally. Setup no longer runs a broad dependency update. If an existing lock is incompatible, retain it and use a separate task checkout for an explicit new resolution. An existing lock selects its exact `BUNDLED WITH` version; a missing installation fails rather than silently choosing another Bundler. Reference setup below can install the captured Bundler into task storage.

### Match a named hosted toolchain

The workflow captures the lint, Ruby 3.3 coverage/unit, Ruby 4.0/Rails 8.1 and Ruby 3.0/Rails 6.0 environments immediately after `ruby/setup-ruby`. Each capture contains its native lock and structured identities. Artifact names are `ci-local-lint-attempt-N`, `ci-local-unit-attempt-N`, `ci-local-rails-4.0-8.1-attempt-N`, and `ci-local-rails-3.0-6.0-attempt-N` (seven-day retention). Obtain them through trusted access to one named repository run and attempt. Extract their row directories into one reference directory; local JSON does not authenticate its own provenance. A capture records environment selection before tests, and does not establish that the job passed. The Ruby 3.0/Rails 6.0 reference is captured on `main`, version-tag and manually dispatched full-matrix runs, since that row does not run on pull requests. References from `workflow_dispatch` use the full booted profile; replay them with `--full`.

Each selected row needs `environment.json` and `Gemfile.lock` under its own `lint/`, `unit/`, `rails-4.0-8.1/`, or `rails-3.0-6.0/` directory. Missing rows, mixed attempts/events/source SHAs, contradictory inputs, malformed records and changed lock bytes refuse before provisioning. Partial reruns cannot be assembled into one fictitious attempt; narrow `--only` if evidence exists for fewer rows.

```bash
# In a clean, committed candidate with compatible dependency/config inputs:
WOODS_CI_LOCAL_BUNDLE=/path/to/task-storage script/ci-local \
  --reference /path/to/reference --run-id 12345 --attempt 1 --setup --hosted-pr
WOODS_CI_LOCAL_BUNDLE=/path/to/task-storage script/ci-local \
  --reference /path/to/reference --run-id 12345 --attempt 1 --check --hosted-pr
WOODS_CI_LOCAL_BUNDLE=/path/to/task-storage script/ci-local \
  --reference /path/to/reference --run-id 12345 --attempt 1 --hosted-pr \
  --rspec-seed 43656 --report-dir /path/to/new-reports
# For a captured push run, use --full in place of --hosted-pr.
```

Reference setup uses task-local mise data/cache/state/config directories below the bundle root's `mise/` directory; `WOODS_CI_LOCAL_MISE_ROOT` can select another task directory. It installs the exact captured Ruby release if absent, verifies engine/release/revision, RubyGems and runtime/gem platforms, installs the exact Bundler into a row-specific gem home, and installs the captured lock frozen. A Ruby/RubyGems/platform mismatch stops before installing Bundler. Setup does not upgrade RubyGems automatically; a different shipped RubyGems version needs a matching task-owned Ruby installation before retrying. Ruby 3.0 may need the compile settings shown above. Missing build prerequisites or unavailable recorded versions are errors, with no fallback to a newer release.

Each reference row runs in a complete local clone of the candidate at the native Gemfile path, preserving `exe/`, package resources, and relative path dependencies across Bundler 2.2/2.5/4. Row storage includes the candidate's canonical checkout path and commit, run, attempt and row. Every check/run verifies the binding, clean candidate and clone, lock bytes, and actual Bundler-selected Woods root, executable, version file, Gemfile and lock. A mismatched existing profile refuses without relinking or overwriting it. Candidate development locks are left alone. Reports and coverage produced inside these row clones remain at the printed row paths.

Matching requires exact Ruby engine/release/revision, RubyGems, Bundler, runtime/gem platforms, lock bytes, selected gem name/version/platform triples, and row-specific effective Puma/sqlite inputs. The base Gemfile, selected appraisal, gemspec and version-file bytes must match the capture. Reference and candidate source SHAs are recorded separately: a later clean commit with those dependency inputs unchanged may use the older toolchain reference. Changed workflow/runner/RSpec-setup/regression hashes are reported, not represented as hosted validation of the new source. Code, specs and command/profile behavior still require qualification on that candidate.

OS, Ruby executable bytes and runner image are reported independently as match/different/unknown. They do not block native toolchain matching. The claim is **toolchain matched to the named run; environment replay and the hosted result for this candidate are not established**. Native extension bytes, linked libraries, services, machine load/scheduling and omitted lanes remain outside that claim. A reference is a historical selection, not proof that floating hosted setup still selects it today.

RSpec children clear inherited `SPEC_OPTS`, `RSPEC_OPTS`, Bundler's saved original overrides, alternate lock selection and Ruby injection options. Booted commands explicitly select the checked-in `.rspec`, bypassing user and `.rspec-local` option files. The unit runner retains its explicit options and reporting. `--rspec-seed` and `--report-dir` apply only to booted RSpec processes; unit seeds/reports remain owned by `script/parallel-rspec`. Default incremental depth remains 8 operations/seed 1 for both rows; `--full` remains 60/1,2,3 for both, while `--hosted-pr` runs only the row a hosted pull request runs, Ruby 4.0/Rails 8.1, at 8/1. Ruby 3.0/Rails 6.0 runs on `main` and tags only, so a pull-request reference has no record for it. Incremental-operation seeds and RSpec order seeds are separate inputs. Uncaptured hosted RSpec orders remain unknown.

The shared capture/observation helper is `script/ci_local_environment.rb`. Run its focused contract with `bin/rspec spec/ci/ci_local_environment_spec.rb` under each supported qualification pair. Bundler 4 fixture preparation requires the locally installed fixture gems and their cached `.gem` archives: the spec finalizes package checksums through Bundler's local specification/checksum/lock APIs before frozen activation, and refuses a missing archive. This affects temporary test locks only; application locks and production checksum/frozen validation retain their normal behavior. `--add-checksums` is unsuitable for this offline fixture preparation because its Bundler implementation enables remote sources.

## Keep public surfaces synchronized

A pull request is incomplete when behavior and user guidance disagree.

Update the canonical owner for any changed contract:

| Change | Documentation owner |
|---|---|
| Install or first run | `docs/GETTING_STARTED.md` |
| Agent-operated installation | `docs/AGENT_SETUP.md` |
| Configuration key/default | `docs/CONFIGURATION_REFERENCE.md` |
| MCP setup or registered tools | `docs/MCP_SERVERS.md` |
| Agent query workflow | `docs/AGENT_GUIDE.md` |
| Console removal | `docs/CONSOLE_REMOVED.md` |
| Major-version behavior | `docs/UPGRADING_TO_2.md` |
| Compatibility or deprecation policy | `docs/COMPATIBILITY.md` |
| Failure diagnosis | `docs/TROUBLESHOOTING.md` |

If a rake task, executable, MCP tool/argument, config key, setup step, or diagnosis path changes, inspect all seven
distributed skills under `plugin/skills/`. Update affected skills in the same Woods PR and bump
`plugin/.claude-plugin/plugin.json` when skill content changes.

The plugin is published through the [`lost-in-the/plugins`](https://github.com/lost-in-the/plugins) marketplace as a git-subdir reference. Open and cross-link a paired marketplace PR when compatibility metadata, the entry, or its ref must change. Skills must check the installed Woods version and must not document unreleased capabilities as available.

Update `CHANGELOG.md` for user-visible changes. Internal refactors and typo-only documentation fixes normally do not need an entry.

## Pull request evidence

Keep each pull request to one problem with no unrelated cleanup.
Include:

- the single problem, user-visible outcome, and public GitHub issue or discussion link (with maintainer scope agreement
  for nontrivial feature or architecture work; small typo and documentation fixes are exempt);
- implementation scope and important tradeoffs;
- actual verification commands you ran, their results, and your environment (Ruby/Rails versions, OS/container);
- limits and lanes not run locally (such as the full suite, booted Rails rows, or live backends left to CI);
- public docs and plugin impact;
- migration, compatibility, security, and rollback notes when applicable;
- screenshots or transcript excerpts only when they materially verify behavior.

Do not use empty assertions or output-only tests.
A regression test must fail before the fix and exercise the same runtime path as production behavior.

## Code conventions

- Add `# frozen_string_literal: true` to Ruby files.
- Document public APIs with YARD where it improves their contract.
- Rescue `StandardError` or a narrower class; never use a bare rescue.
- Extractors return `Array<Woods::ExtractedUnit>`.
- Keep MCP stdout free of non-protocol output.
- Prefer explicit structured errors over suppressing a failure.

By contributing, you agree that your contribution is licensed under the [MIT License](LICENSE.txt).

## Release flow

`main` is the development branch. It carries an alpha marker before the first prerelease of a version line and after reopening development following a final release. During beta/RC iteration, it retains the last prepared prerelease version until the next `release:prepare`. Every published release is identified by its exact tagged commit; later commits on `main` are not that release even if `Woods::VERSION` is unchanged.

| State | `Woods::VERSION` | Tagged | On RubyGems | Documentation links point at |
|---|---|---|---|---|
| Development | `X.Y.Z.alpha` | never | never | `main` |
| Beta | `X.Y.Z.betaN` | `vX.Y.Z.betaN` | prerelease | the tag |
| Release candidate | `X.Y.Z.rcN` | `vX.Y.Z.rcN` | prerelease | the tag |
| Release | `X.Y.Z` | `vX.Y.Z` | stable | the tag |

RubyGems treats any letter in a version as a prerelease, so a `~> 1.6` or `~> 2.0` constraint never resolves a beta or a release candidate. Adopting one is explicit: `gem "woods", "2.0.0.beta1"`.

`spec/release_v2/version_state_spec.rb` verifies that VERSION is either an alpha or the changelog carries its dated heading, and that the four `release-state` documentation fences match the state VERSION declares. Those checks do not establish that a checkout is the published release.

For Git-sourced candidates, record the locked Git revision, loaded gem path, and working-tree changes alongside `Woods::VERSION`. Version-only preflight establishes the declared version, not whether a particular post-tag fix is present. Match capability claims to the pinned commit or published tag. Generated release-state links continue to describe the prepared version; use the candidate commit when linking evidence about unreleased changes.

### During feature work

- Do not edit `lib/woods/version.rb` by hand.
- Leave the `release-state` fences alone. `release:prepare` rewrites them.
- Put changelog entries under `## [Unreleased]`, beneath one of its `###` headings, or in an optional `changelog/<type>_<slug>.md` file. Entry files avoid conflicts between parallel branches; inline entries remain supported. Duplicate headings merge at release time, in the order they first appear.

Entry files contain nonempty UTF-8 Markdown without ATX (`#`) or setext
(underlined) headings, starting with a `- ` list item
and indented continuation lines. For example, `changelog/fixed_watch-restart.md`
can contain `- Preserve pending work across watch restarts.` Supported types are
`added`, `build`, `changed`, `dependencies`, `documentation`, `fixed`,
`performance`, `security`, `testing`, and `upgrade-notes`. Slugs start with a
lowercase letter or digit and use lowercase letters, digits, hyphens, or
underscores. Use one unique file per change; do not copy its entry into
Unreleased as well. Keep entry files directly inside a real `changelog/`
directory; all nested directories and symlinks are refused before preparation,
including ones whose names do not end in `.md`. Regular files with other
extensions are left untouched.
[Compatibility](docs/COMPATIBILITY.md) says which changes need an `upgrade-notes` entry.

`release:prepare` appends entry files in filename order after inline Unreleased
entries, folds them through the same heading merger, and deletes exactly the
consumed files. It validates every entry and documentation rewrite before
changing any files; an invalid entry or a later refusal preserves all entries.
A prepared release has an empty Unreleased section and no entry files. During
an ordinary beta cycle, entry files may accumulate even with an empty Unreleased section while
VERSION stays at the previous beta; the tag validator always rejects entry
files at the candidate release SHA, regardless of inline notes or the version.

The Bundler tasks `release`, `release:rubygem_push`, and
`release:source_control_push` are blocked, including their prerequisites.
Use the preparation tasks below; tagging and publishing remain maintainer steps.

### Preparing a release

One command per transition. It never commits, tags, pushes, or publishes.

| Transition | Command |
|---|---|
| Alpha to the first beta | `bin/rake "release:prepare[2.0.0.beta1]"` |
| Beta to the next beta or a release candidate | `bin/rake "release:prepare[2.0.0.rc1]"` |
| Release candidate to the release | `bin/rake "release:prepare[2.0.0]"` |
| After a final release publishes, reopen development | `bin/rake "release:reopen[2.1.0.alpha]"` |

`release:prepare` refuses a dirty working tree, a version that moves backwards, a version whose base is not the line `main` is developing, and an alpha target. It then bumps VERSION, folds `## [Unreleased]` and optional entry files into `## [<version>] - <date>` with one block per `###` heading, restates the fences, regenerates the surface inventory, and prints the tag and dispatch commands. Every rewrite is computed before any of it is written, so a refusal leaves the working tree untouched.

`release:reopen` accepts only a final release and a strictly later alpha. It does not reopen a beta/RC or move the same version line backwards to alpha. Continue prerelease development with Unreleased notes or changelog fragments, then use `release:prepare` for the next forward beta, RC, or final when authorized.

When an unpublished alpha needs a minor release instead of a patch, use
`bin/rake "release:retarget[2.1.0.alpha]"` from `2.0.1.alpha`. Retarget accepts
only the next minor `X.Y.0.alpha`, refuses a dirty checkout or any local release
tag for the current or target line, and leaves changelog entries untouched.
Fetch release tags before using it. It updates VERSION and the generated fences
without committing, tagging or publishing. Retarget main before tagging a
separate maintenance release from its previous development line.

A final release also absorbs every prerelease section of its own base version. Cutting `2.0.0` folds `## [2.0.0.beta1]` and `## [2.0.0.rc1]` into `## [2.0.0] - <date>` and removes their headings, prerelease entries first and anything written after them second, so the notes a user reads for 2.0.0 are the whole story rather than three fragments. An empty `## [Unreleased]` is therefore legitimate for a final release cut straight from a release candidate. A beta or a release candidate has nothing to absorb, so an empty Unreleased section without entry files refuses: there is nothing new to publish.

Review the diff and run the release contracts:

```bash
bin/rspec spec/release_v2
bin/rake release_v2:verify_surface_inventory
bin/rspec spec/integration/packaged_gem_spec.rb
```

Then commit and open a pull request. The release commit lands on `main` through review like any other change.

### Before tagging any release candidate

This applies to main releases, prereleases, and maintenance releases.
The maintainer must check the private security inventory and account for each open advisory on every target line.
Record each as fixed in the exact candidate, not affected, or explicitly deferred with an owner, reason, and follow-up.
Have a second reviewer check the dispositions and evidence privately.
Neither a successful CI run nor a count of draft advisories satisfies this gate.
If you cannot see the private inventory, stop and get sign-off from the maintainer.
If the candidate or inventory changes, reconfirm the review before proceeding.

Keep advisory evidence in the private advisory workspace.
Keep advisory identifiers, private branches, and evidence out of CI, dispatch payloads, and public output.
From a trusted main checkout, the maintainer can check the candidate identifiers before tagging:

```bash
RELEASE_SHA='<full-candidate-sha>' \
  RELEASE_REVIEWED_SHA='<full-maintainer-reviewed-sha>' script/validate-release-review
```

This command only checks that the sign-off is for the same candidate.
It does not authenticate the private review or prevent a direct tag push.
The release environment must require reviewers; a timer is not a substitute.
At protected publication approval, reconfirm the private sign-off still applies.
Do not derive the reviewed SHA from the tag or CI output to fill a missing sign-off.

### After the release commit merges

A release is pinned by its tag, never by a branch:

| Step | Command | What guards it |
|---|---|---|
| Tag the merge commit | `git tag v<version> <merge-sha> && git push origin v<version>` (lightweight or annotated both work) | `script/validate-release` requires the tag to sit on `main` history (or the explicitly approved maintenance history below), match `Woods::VERSION`, match the dated `CHANGELOG.md` heading, and not be an alpha |
| Trigger the release workflow | Use the dispatch command below (requires Contents write) | The workflow requires the reviewed SHA to match the candidate, validates the tag-push CI run and artifact, and tests the installed package before publishing |
| Verify publication | `gem info woods --remote` shows the new version; for a prerelease, `gem info woods --remote --prerelease`. The README gem badge updates on its own | just before pushing, the workflow re-runs `script/verify-release-tag` so a tag that moved since validation aborts the publish |

Use the green CI run started by the tag push, not a branch run on the same commit:

```bash
gh api --method POST repos/lost-in-the/woods/dispatches \
  -f event_type=release -F 'client_payload[tag]=v<version>' \
  -F 'client_payload[ci_run_id]=<tag-push-run-id>' \
  -f 'client_payload[reviewed_sha]=<full-maintainer-reviewed-sha>'
```

Nothing is published from a laptop: the workflow builds and pushes the gem from the validated CI artifact, so the bytes on RubyGems are the bytes CI tested. `rake release` and `rake release:rubygem_push`, which `bundler/gem_tasks` installs, are blocked for that reason.

After a final release publishes, reopen development with `release:reopen` in a follow-up pull request.

### When a dispatch fails

`release-context` and `publish` both check out `github.sha`, the default
branch's tip at dispatch time, not the tag: `release-context` re-validates the
named CI run, checks required reviewers and admin bypass on the live `release` environment, and runs
`script/validate-release`; `publish` runs `script/verify-release-tag` and
pushes the downloaded artifact. Only `package-test` checks out
`needs.release-context.outputs.release-sha`, the tag's own commit, because
that is what CI actually built and tested. The gem bytes `publish` pushes were
built by CI at `release-sha`; `publish` never rebuilds them.

That split decides the fix for a failed dispatch:

| What failed | Lives in | Fix |
|---|---|---|
| `script/validate-release-run`, `script/validate-release`, `script/verify-release-tag`, or the workflow files themselves | main, read at `github.sha` | merge the fix to main, then re-dispatch at the same tag; the tag never moves |
| Live `release` environment settings (protection rule, admin bypass) | GitHub environment configuration, not the tree | fix the setting directly; no commit or re-dispatch needed |
| Anything under `spec/` or `lib/` that `package-test` actually runs against the candidate | the tagged commit, read at `release-sha` | a main-only fix does not reach the candidate; merge it, then move the tag to the new main tip and get a fresh CI run on it |

Both failure classes happened in the beta1 dispatch: a `REQUIRED_CI_JOBS`
prefix left behind by a `ci.yml` job rename was a validator fix that needed
only a merge and a re-dispatch; two `packaged_gem_spec.rb` smoke failures
traced to hard-coded `2.0.0` literals needed the tag moved to the commit that
fixed them, because the candidate job runs the spec file at the tag.

**Moving a tag is acceptable only before publication.** Once `publish` has
pushed the gem to RubyGems, the tag is the permanent, immutable record of what
was published; move it before that point only, with
`git tag -f v<version> <new-sha> && git push --force origin v<version>` run by
the maintainer, followed by a fresh CI run on the new tag SHA before
re-dispatching.

### Publishing the GitHub Release entry

The workflow deliberately creates no GitHub Release: the API cannot bind an
existing tag to an expected commit atomically, so automating it would race the
tag's own verification. Once `gem info woods --remote` (or `--remote
--prerelease`) confirms publication, create the entry by hand:

```bash
gh release create v<version> --verify-tag --notes-file <file>            # release
gh release create v<version> --verify-tag --prerelease --notes-file <file> # beta or rc
```

`--verify-tag` refuses if the tag is missing or moved. Write `<file>` as a
short body that links `CHANGELOG.md` at the tag itself (not at `main`) and
anchors straight to that version's dated heading, so the note a reader lands
on always matches the bytes RubyGems published.

### One-off 1.6.3 security maintenance release

This section records the published 1.6.3 preparation flow. Its approved SHA,
base and test profile remain fixed; new 1.6.x work uses the separate 1.6.4
profile below rather than changing the published candidate.

The [security policy](SECURITY.md#supported-versions) supports 1.6.x security
fixes until 2027-02-20. The legacy maintenance exception is `v1.6.3` from the
short-lived `release/1.6.3` branch, descending from the
immutable v1.6.2 commit `4b40e17fd68122a70ccf00d9d2ffb8af42171d3d`.
This is a stable patch, separate from the next v2 prerelease; it does not declare
v2 final or establish a general-purpose maintenance publishing path.

`script/release_profile.rb` on trusted main owns this exact tag/branch/base and
its required CI jobs. `MAINTENANCE_APPROVED_SHA` starts as `nil`: publication
fails closed until a **separate reviewed main PR** pins the exact prepared
maintenance commit. Neither a dispatch parameter nor candidate code can choose
another profile, branch, base, SHA or weaker CI requirements. The SHA binds the
whole reviewed candidate, including its CI definition and installed-package
tests; review those files as release controls, not just their job names.

The preparation order is:

1. Merge the main-side maintenance policy/tooling PR. Before creating the remote
   target, confirm its effective branch rules require pull requests and prevent
   force pushes and deletion; configure those rules before creating the target. The GitHub
   rules API can check `release/1.6.3` before the branch exists.
2. Create that target from the immutable v1.6.2 commit. Review the narrow security
   backport and its legacy preparation adapter against that line. Confirm the
   inherited automatic tag-push publisher remains disabled before any maintenance tag exists.
3. Use the legacy adapter's `release:reopen[1.6.3.alpha]` and
   `release:prepare[1.6.3]` transitions in clean, separately reviewed commits.
   The adapter owns the legacy documentation profile; do not copy v2 fences or
   surface claims into v1, and never hand-edit VERSION.
4. Review and merge the prepared candidate into `release/1.6.3`. Require passing
   unit, booted Rails, installed-package, lint, coverage, security and build
   jobs. Review the complete CI and package-test implementation at that SHA.
   Then pin that **exact final commit** in `MAINTENANCE_APPROVED_SHA` through the
   separate main PR. No pin means no maintenance release.
5. Only after the pin merges, the maintainer may tag that exact commit and wait
   for its tag-push CI run. Dispatch uses the ordinary tag/run-ID payload.
   Every exact maintenance matrix row in the trusted profile must succeed;
   missing, duplicated, skipped or failed rows refuse publication.

[Temporary security-advisory forks](https://docs.github.com/en/code-security/tutorials/fix-reported-vulnerabilities/collaborate-in-a-fork)
do not run CI or enforce destination branch protections when the advisory is
merged. Review and test those patches privately, then require the upstream CI
matrix triggered by the push to `release/1.6.3` before pinning its prepared SHA.
A private test report cannot replace the upstream tag-push run and immutable
artifact required for publication. Keep the advisory unpublished until the fixed
gems are available.

The validators require the approved SHA to remain reachable from the freshly
fetched maintenance branch and to descend from the fixed legacy base. They retain
exact tag/VERSION/changelog checks, the unpublished-version check, one immutable
CI artifact ID/digest, and protected `release` environment approval. Both Ruby
package-test rows install that same artifact and run the pinned v1-specific
`maintenance_packaged_gem_spec.rb` outside the repository load path. The oldest
Ruby maintenance row explicitly activates MCP 0.23.0, the reviewed security
floor; the latest row resolves the candidate's supported SDK range. Candidate
code still executes only in secret-free, read-only jobs. After environment
approval, maintenance history/publication checks run again before requesting
RubyGems credentials; the remote tag is checked again immediately before push.

A candidate fix or changed prepared SHA requires a new reviewed main pin and a
fresh tag-push CI run. Updating main's tooling alone never authorizes different
candidate bytes. Main's v2 release contract remains unchanged. Do not create or
push tags, dispatch, publish, or claim 1.6.3 is available during preparation.

### One-off 1.6.4 security maintenance release

The next legacy maintenance profile allows only `v1.6.4` from `release/1.6.4`,
descending from the immutable published v1.6.3 commit
`60d6b7c4a3ddc421073f1fb57a7249eccb77826e`. Its approved candidate is
`11672856b09d30b9fb3ac40c17aa336e795b91e7`, pinned by `V1_PATCH_APPROVED_SHA`
in trusted main's `script/release_profile.rb`. All 19 required jobs passed in
[protected-branch CI run 36205164768](https://github.com/lost-in-the/woods/actions/runs/36205164768).
The published 1.6.3 pin and the separate 2.0.1 profile remain independent.

1. Before creating the remote `release/1.6.4` target, require pull requests and
   prevent force pushes and deletion through its effective branch rules. Create
   it from the fixed v1.6.3 commit and keep the backport limited to that line.
2. Use the inherited legacy `release:reopen[1.6.4.alpha]` and
   `release:prepare[1.6.4]` adapter in clean, separately reviewed commits. Keep
   the old automatic publisher disabled. Do not hand-edit VERSION or transplant
   v2 documentation fences. The candidate PR targets `release/1.6.4`.
3. Review the candidate's own CI definition, branch trigger and package tests.
   Adding a branch trigger on main does not update the legacy branch. Require
   every exact legacy matrix row listed in trusted main's maintenance profile:
   unit, booted Rails, installed package, lint, coverage, security and build,
   plus the 1.6.4-only `Maintenance security backends` job with real PostgreSQL
   and MySQL. The published 1.6.3 job list stays unchanged.
   After upstream branch CI passes, pin its exact prepared SHA through a
   separate reviewed main PR. Private qualification does not replace this CI.
4. Only after that pin merges may the maintainer tag the candidate and dispatch
   its successful **tag-push** CI run. Both package rows test the same immutable
   artifact using `maintenance_packaged_gem_spec.rb`. The trusted profile emits
   MCP `0.23.0` for the Ruby 3.0 row; the newer Ruby row resolves the supported
   SDK range. v2 profiles emit no legacy SDK floor and use normal v2 tests.

All branch/base, exact SHA, tag/VERSION/changelog, unpublished-version,
immutable-artifact and protected-environment checks apply. Maintenance history
and publication checks repeat after approval, before RubyGems credentials; the
remote tag is verified immediately before push. A changed candidate requires a
new reviewed pin and fresh CI. Keep private qualification and advisory details
private until the fixed gems are available. The approved pin does not itself
publish a release or change live branch rules; the remaining gates still apply.

### One-off 2.0.1 security maintenance release

The separate v2 maintenance profile allows only `v2.0.1` from `release/2.0.1`,
descending from the immutable v2.0.0 commit
`838252a79b89846937be6dbd21e283fa7cad897f`. Its approved candidate is
`07442a730c3d8f305711d81b3242bcb136433bd3`, pinned by `V2_MAINTENANCE_APPROVED_SHA`
in trusted main's `script/release_profile.rb`. All 24 required jobs passed in
[protected-branch CI run 36205538304](https://github.com/lost-in-the/woods/actions/runs/36205538304).
The pin does not publish a release; fresh tag CI and artifact checks still apply.
The legacy 1.6.3 and 1.6.4 profiles, SHA pins, CI rows and SDK floors are independent.

1. Merge the trusted tooling and complete the separately reviewed move of main
   to the 2.1 development line before a 2.0.1 tag exists. Keep the minimal 2.0.1
   patch separate from main's accumulated development changes.
2. Before creating the remote `release/2.0.1` branch, require pull requests and
   prevent force pushes and deletion through its effective branch rules. Create
   it from the fixed v2.0.0 commit, then review the narrow backport and release
   controls on that line.
3. Use the supported `release:reopen[2.0.1.alpha]` and
   `release:prepare[2.0.1]` tasks in clean, separately reviewed commits. Never
   edit VERSION or generated fences by hand. The generic preparation report's
   instruction to merge into main does **not** apply to this candidate: its PR
   targets `release/2.0.1`.
4. Require the normal v2 CI contract, including live backends, MCP transports
   and minimum dependencies, and review the complete candidate CI and package
   tests. The maintenance branch needs the reviewed v2 CI definition with its
   branch trigger; adding that trigger on main alone does not update the branch.
   After upstream branch CI passes, pin its exact final SHA through a separate
   reviewed main PR. A private report is not a substitute for upstream CI.
5. Only after that pin merges may the maintainer tag the exact candidate and
   dispatch with its successful **tag-push** CI run ID. The release workflow
   runs normal `spec/integration/packaged_gem_spec.rb` on the same immutable
   artifact in both Ruby/Rails package rows. It does not select the v1 job set,
   legacy package spec or MCP 0.23.0 exception.

All maintenance profiles require fresh branch/base and tag checks, exact
VERSION/changelog agreement, an unpublished version, an immutable CI artifact
and protected environment approval. They repeat history/publication validation
after approval, before requesting RubyGems credentials, and verify the remote
tag immediately before push. A changed candidate needs a new reviewed main pin
and fresh tag-push CI. Keep the advisory unpublished until fixed gems are
available. Tags, dispatch, publication and live branch rules remain maintainer
steps; this runbook does not execute them.

### Maintenance CI compatibility

The 1.6.4 profile intentionally has no C-locale artifact-reader CI lane; its
legacy matrix and installed maintenance-package contracts define its validation.
The trusted-main 2.0.1 profile omits `exact_ci_jobs` and `package_spec`, so it
inherits the normal v2 required-job list and
`spec/integration/packaged_gem_spec.rb`. An omitted override does not select
legacy jobs or waive validation. Review candidate CI against trusted-main
`script/release_profile.rb` and `script/validate-release-run`.

### Approved 1.6.5 and 2.1.1 security maintenance profiles

The separate `1.6.5` and `2.1.1` maintenance profiles pin their reviewed
protected-branch candidates in trusted main's `script/release_profile.rb`:

- `v1.6.5` (`release/1.6.5`, immutable base `v1.6.4` `11672856b09d30b9fb3ac40c17aa336e795b91e7`):
  `V1_SECURITY_APPROVED_SHA = '72df35f87ec41f1706d564acacebbf1b8ed65118'` after all 19 required jobs passed in
  [protected-branch CI run 47970752348](https://github.com/lost-in-the/woods/actions/runs/47970752348).
- `v2.1.1` (`release/2.1.1`, immutable base `v2.1.0` `cdd330f709cca9f47302390799641b986f08e213`):
  `V21_SECURITY_APPROVED_SHA = '8b576a70f463da18d441b8c09db3728cb06a535f'` after all 25 required jobs passed in
  [protected-branch CI run 47970707222](https://github.com/lost-in-the/woods/actions/runs/47970707222).

Keep all previously published profile pins unchanged. Any candidate change
requires a new reviewed pin and fresh tag-push CI.

`1.6.5` retains the 19-job legacy matrix, real security backends, installed
maintenance-package spec, and MCP `1.2.0` activation floor for the oldest Ruby
package row (matching its `mcp >= 1.2, < 2.0` security dependency upgrade; published
`1.6.3` and `1.6.4` profiles retain `0.23.0`).
`2.1.1` uses the normal v2 CI and installed-package contract.
Every profile still requires fresh tag-push CI, the same immutable gem
artifact, protected-environment approval, and post-approval history and
pre-push tag verification.
Tags, dispatch, publication and live branch rules remain maintainer steps.
The approved pins do not perform those steps or skip their remaining gates.

### Stable branches

A stable branch is `N-M-stable`, cut from the release tag. Create one only when a released line needs a patch after a newer major has shipped on `main`; until then, `main` is the development branch. The explicitly approved short-lived maintenance exceptions above do not establish an `N-M-stable` branch.

### What coding agents may do

Agents may run `release:prepare` and `release:reopen` when asked, report the commands those tasks print, and prepare the pull request. Agents must not edit `lib/woods/version.rb` or the `release-state` fences by hand, create or push tags, dispatch the release workflow, or run any form of `gem push`. See `.claude/skills/release-flow/SKILL.md`.
