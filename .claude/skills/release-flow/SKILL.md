---
name: release-flow
description: Woods release flow: the version states `main` moves through, the one command per transition, and the line between what an agent may run and what only a maintainer does. Use when asked to cut, prepare, tag, or publish a release, to bump the version, to fold the changelog, or when a release check fails (an alpha tag refused, a stale `release-state` fence, a missing dated changelog heading).
---

# Release Flow

`main` is the development branch. It starts a version line at alpha and
retains the last prepared beta/RC version during prerelease iteration. After a
final release, `release:reopen` moves it to a later alpha. A published release
is the exact tagged commit, not every checkout reporting that version.

`CONTRIBUTING.md` (the "Release flow" section) is the canonical user-facing
document. This skill is the agent-facing version: the rules, the commands, and
what to report.

## 1. The four states

| State | `Woods::VERSION` | Tagged | On RubyGems | Docs and gemspec URIs point at |
|---|---|---|---|---|
| Development | `X.Y.Z.alpha` | never | never | `main` |
| Beta | `X.Y.Z.betaN` | `vX.Y.Z.betaN` | prerelease | the tag |
| Release candidate | `X.Y.Z.rcN` | `vX.Y.Z.rcN` | prerelease | the tag |
| Release | `X.Y.Z` | `vX.Y.Z` | stable | the tag |

RubyGems treats any letter in a version as a prerelease, so a `~> 1.6` or
`~> 2.0` constraint never resolves a beta or a release candidate. An adopter
takes one explicitly: `gem "woods", "2.0.0.beta1"`.

The state is derived from `Woods::VERSION` alone, by
`Woods::Release::VersionState`. This is the declared version state, not proof
that the checkout is the published tag. For a Git-sourced candidate, record the
locked revision, loaded gem path, and working-tree changes as well as VERSION.
Use that commit for unreleased capability checks and evidence links; generated
release-state links still describe the prepared version.

## 2. Rules during ordinary feature work

- **Never edit `lib/woods/version.rb` by hand.** Only `release:prepare`,
  `release:reopen`, and `release:retarget` write it.
- **Changelog entries go under `## [Unreleased]`**, beneath one of its
  `###` headings, **or in `changelog/<type>_<slug>.md`** (format and supported
  types in CONTRIBUTING.md). Entry files begin with a Markdown list item and contain no headings. An entry directly under `## [Unreleased]` with no heading
  blocks the next release. Duplicate headings are fine; they merge at release
  time, in the order they first appear.
- **Never hand-edit a `release-state` fence.** The four fences (README version
  banner, both CONTRIBUTING repository-link paragraphs, the upgrade guide's
  availability note) are generated from VERSION by `Woods::Release::Notes`.
- **Never promise an unreleased capability as available** in `plugin/skills/`.
  The distributed plugin has its own version and is not coupled to the gem's.

## 3. One command per transition

Each command refuses a dirty working tree. None of them commits, tags, pushes,
or publishes.

| Transition | Command |
|---|---|
| Alpha to the first beta | `bin/rake "release:prepare[2.0.0.beta1]"` |
| Beta to the next beta or a release candidate | `bin/rake "release:prepare[2.0.0.rc1]"` |
| Release candidate to the release | `bin/rake "release:prepare[2.0.0]"` |
| After a final release publishes, reopen development | `bin/rake "release:reopen[2.1.0.alpha]"` |
| Retarget an unpublished alpha to the next minor line | `bin/rake "release:retarget[2.1.0.alpha]"` |

`release:retarget` accepts only an alpha and the next minor `X.Y.0.alpha`.
For example, it moves `2.0.1.alpha` to `2.1.0.alpha`. Fetch release tags first:
it refuses local tags for either version line, as well as dirty trees, beta/RC
inputs and final inputs. It does not fold notes, commit, tag or publish. Retarget
main before tagging a separate maintenance release from its previous line.

`release:prepare` bumps VERSION, folds `## [Unreleased]` and optional entry files into
`## [<version>] - <date>` with one block per `###` heading, leaves an empty
Unreleased behind, restates the fences, regenerates the surface inventory, and
prints the tag and dispatch commands. Entry files are folded in filename order
after inline entries, then only the consumed files are removed. Invalid types,
empty entries, headings, symlinks, or nested directories refuse before any write. A prepared release
has no entry files; the tag validator rejects any leftovers at the release SHA
even if more inline Unreleased notes exist. Ordinary beta-cycle work can still
collect new entries before the next prepare. `release:reopen` sets the next alpha and
restores the alpha documentation state; it leaves the changelog alone. Reopen
accepts only a final release and a strictly later alpha. It rejects beta/RC
inputs; do not hand-edit VERSION or force a backwards transition to satisfy an
alpha-only reading of the development policy.

Every rewrite is computed before any of it is written, so a refusal leaves the
working tree untouched. Never "finish" a refused prepare by hand.

`release:prepare` also runs `release:preflight` and prints its report before
the tag and dispatch commands: three advisory, no-write checks for the live
prerequisites a dispatch cannot verify until it is already running (the
`release` environment's required reviewers and admin-bypass setting, via `gh
api`; whether `REQUIRED_CI_JOBS` in `script/validate-release-run` still
matches `ci.yml`'s job names; whether both `download-artifact` steps in
`release.yml` set `merge-multiple: true`). A `WARNING` does not block
`prepare`; a missing or failing `gh` shows `SKIPPED` rather than failing it.
Run it alone with `bin/rake release:preflight`.

A **final** release also absorbs every prerelease section of its own base
version: cutting `2.0.0` folds `## [2.0.0.beta1]` and `## [2.0.0.rc1]` into
`## [2.0.0] - <date>` and removes their headings, prerelease entries first and
anything written after them second. So an empty `## [Unreleased]` is legitimate
for a final release cut straight from a release candidate, and is a refusal for
a beta or a release candidate without entry files, which has nothing to absorb.

It refuses a version that moves backwards, a version whose base is not the line
`main` is developing (`2.0.0.alpha` releases only `2.0.0`), an alpha target for
`prepare`, and a non-alpha target for `reopen`.

## 4. What an agent may and may not do

**May**: run the appropriate transition task when asked; review and report the diff; run the
checks below; write the commit and pull request; quote the tag and dispatch
commands the task printed.

**May not**: edit VERSION or a fence by hand; create, move, or push a tag; run
`gem push`, `rake release`, `rake release:rubygem_push`, or
`rake release:source_control_push` (the Rake mutation tasks are blocked and abort); trigger the `repository_dispatch` release workflow. Tagging
and dispatch are maintainer steps, always.

Before handing off any tag or dispatch command, point the maintainer to
[the pre-tag security review](../../../CONTRIBUTING.md#before-tagging-any-release-candidate).
If the private inventory is inaccessible or any disposition is missing, stop for maintainer sign-off.
Keep private details out of the checkout, dispatch payload, and logs.
The release dispatch requires the sign-off's exact candidate SHA, in addition to green tag-push CI.
Never infer sign-off from CI or copy the CI SHA to stand in for a missing review.

## 5. Checks to run after a transition

```bash
bin/rspec spec/release_v2
bin/rake release_v2:verify_surface_inventory
bin/rspec spec/integration/packaged_gem_spec.rb
bin/rspec
bin/rubocop
```

`spec/release_v2/version_state_spec.rb` is the enforcement: on any commit,
VERSION is either an alpha or the changelog carries its dated heading, every
fence matches the state, no unregistered fence exists, and the plugin version
stays independent.

## 6. What to report

- the transition, from and to;
- the files the task changed;
- the changelog headings folded into the release section;
- the check results;
- the exact tag and dispatch commands, quoted from the task output, marked as
  maintainer steps.

## 7. Diagnosing a failure

| Symptom | Cause | Fix |
|---|---|---|
| `release:prepare refused: the working tree has uncommitted changes` | uncommitted work | commit or discard first |
| `does not come after the current version` | target moves backwards | pick a later version |
| `main is developing X.Y.Z` | target base does not match the alpha | prepare within the current base, or use the reviewed retarget task for an unpublished alpha; beta/RC lines cannot retarget |
| `the Unreleased section is empty; nothing to release` | a beta or rc with no entries since the last one | there is nothing new to publish |
| `the Unreleased section is empty and no X.Y.Z prerelease section exists` | a final release with nothing to ship | there is nothing to release |
| `entries sit outside a ### heading in Unreleased` | an entry with no `###` block | file it under a heading |
| `release tag ... is an alpha development marker` | an alpha reached a validator | the release commit was skipped; run `release:prepare` |
| `version-banner does not match the ... state` | a fence was hand-edited | restore the exact task-generated fence from the last valid commit; if its renderer changed, fix the release tooling with a reviewed repair (there is no same-version transition) |
| `surface-inventory.json is stale` | a public surface changed | `bin/rake release_v2:write_surface_inventory` |

## 8. When a dispatch fails

`release-context` and `publish` read `github.sha` (main's tip at dispatch
time) for the validators, `script/verify-release-tag`, the workflow files, and
the live `release` environment. Only `package-test` reads `release-sha` (the
tag's own commit), because that is the code CI actually tested; `publish`
pushes the artifact CI built at that commit without rebuilding it.

| What failed | Fix |
|---|---|
| Missing or mismatched reviewed SHA | stop and reconfirm the private review before re-dispatching |
| `script/validate-release-run`, `script/validate-release`, `script/verify-release-tag`, `ci.yml`, `release.yml` | merge to main, re-dispatch at the same tag; the tag does not move |
| The live `release` environment (protection rule, admin bypass) | fix the setting directly; no re-dispatch needed |
| `CI run <id> tested ref is main, expected v<version>` | the dispatch named main's CI run; re-dispatch with the run the tag push started (its branch column reads the tag), nothing to merge |
| `spec/` or `lib/` that `package-test` runs against the candidate | merge the fix, then the maintainer moves the tag to the new main tip, waits for a fresh CI run, and re-dispatches |

**Moving a tag is a maintainer step, and only before `publish` has pushed the
gem.** After publication the tag is permanent. Report which class a failure
belongs to; do not guess at a tag move yourself.

## 9. Publishing the GitHub Release entry

The workflow creates no GitHub Release (`.github/workflows/release.yml` has
no such step, and `spec/release_v2/release_workflow_spec.rb` asserts none
exists), because the API cannot atomically bind an existing tag to an
expected commit. Once RubyGems shows the version published, the maintainer
runs:

```bash
gh release create v<version> --verify-tag --notes-file <file>              # final release
gh release create v<version> --verify-tag --prerelease --notes-file <file> # beta or rc
```

`<file>` links `CHANGELOG.md` at the tag (never at `main`) and anchors to
that version's dated heading. Agents may draft `<file>`'s contents; running
`gh release create` and choosing when to run it are maintainer steps.

## 10. Approved 1.6.3 maintenance exception

The published 1.6.3 profile is retained unchanged. New legacy maintenance work
uses the separate 1.6.4 profile below; do not repin a published candidate.

Follow CONTRIBUTING's **One-off 1.6.3 security maintenance release** runbook.
Only `v1.6.3` from `release/1.6.3`, descending from the fixed v1.6.2 commit,
can use this exception. Trusted main's `script/release_profile.rb` must pin the
exact prepared candidate SHA in a separately reviewed main PR; `nil` disables
publication. Review the candidate's complete CI and package tests before pinning,
since that immutable SHA is the execution trust boundary. Candidate changes need
a new reviewed pin and fresh tag-push CI, not an environment override.

The remote target must be protected before creation. The legacy preparation
adapter must disable the old automatic publisher and use its own supported
`release:reopen` / `release:prepare` transitions; do not hand-edit VERSION or
transplant v2 documentation fences. This is a security patch for the supported
1.6.x line, not a final v2 release or an indefinite stable branch. The usual
maintainer-only tag, dispatch and publication restrictions still apply.

## 11. Approved 2.0.1 maintenance profile

Follow CONTRIBUTING's **One-off 2.0.1 security maintenance release** runbook.
Only `v2.0.1` from `release/2.0.1`, descending from fixed v2.0.0 commit
`838252a79b89846937be6dbd21e283fa7cad897f`, can use this profile.
The reviewed `V2_MAINTENANCE_APPROVED_SHA` pin is
`07442a730c3d8f305711d81b3242bcb136433bd3` after all 24 jobs passed in protected-branch
CI run `36205538304`. No tag or environment parameter can substitute another
candidate. The missing-pin refusal remains enforced.

Use the normal v2 CI contract and `packaged_gem_spec.rb`; the v1 matrix,
maintenance package spec and SDK floor apply only to the legacy profiles. Every maintenance
profile repeats history/publication validation after environment approval.
Review the maintenance candidate's own CI definition and branch trigger, not
only trusted main's workflow.

Main's separate move to 2.1 must precede the 2.0.1 maintenance tag. Prepare the
patch from v2.0.0 through supported reopen/prepare tasks and target its PR at
`release/2.0.1`, overriding the generic preparation report's main destination.
Do not create the remote target before its effective branch protections are
configured. Tagging, dispatch, publication and live rules remain maintainer
steps. The approved pin does not perform those steps or skip their remaining gates.

## 12. Approved 1.6.4 maintenance profile

Follow CONTRIBUTING's **One-off 1.6.4 security maintenance release** runbook.
Only `v1.6.4` from `release/1.6.4`, descending from published v1.6.3 commit
`60d6b7c4a3ddc421073f1fb57a7249eccb77826e`, selects this profile.
The reviewed `V1_PATCH_APPROVED_SHA` pin is
`11672856b09d30b9fb3ac40c17aa336e795b91e7` after all 19 jobs passed in protected-branch
CI run `36205164768`. A missing or mismatched pin still refuses publication.
Published 1.6.3 controls stay fixed.

Protect the remote target before creation. Use the inherited legacy
`release:reopen[1.6.4.alpha]` / `release:prepare[1.6.4]` adapter, keep the old
publisher disabled, and target the candidate PR at `release/1.6.4`. Review the
candidate's own CI branch trigger and full exact legacy matrix before pinning,
including the additional 1.6.4-only `Maintenance security backends` job against
real PostgreSQL and MySQL. Do not add that job to the published 1.6.3 profile.
The trusted profile selects `maintenance_packaged_gem_spec.rb` and emits MCP
`0.23.0` only for activation in the Ruby 3.0 package row. The newer row and all
v2 rows keep their normal dependency selection; v2 emits an empty floor.

Require upstream branch CI before the reviewed pin and successful tag-push CI
for dispatch. All maintenance profiles retain fresh post-approval checks and
the immediate pre-push tag check. Keep advisory details private until fixed
gems are available. Tags, dispatch, publication and live rules remain maintainer
steps; the approved pin does not perform them or skip their remaining gates.

## Approved 1.6.5 and 2.1.1 security maintenance profiles

The separate `v1.6.5` and `v2.1.1` profiles pin their reviewed protected-branch
candidates in trusted `script/release_profile.rb`:
- `V1_SECURITY_APPROVED_SHA` is `72df35f87ec41f1706d564acacebbf1b8ed65118` after
  all 19 jobs passed in protected-branch CI run `47970752348` (`release/1.6.5`,
  immutable base `v1.6.4` `11672856b09d30b9fb3ac40c17aa336e795b91e7`).
- `V21_SECURITY_APPROVED_SHA` is `8b576a70f463da18d441b8c09db3728cb06a535f` after
  all 25 jobs passed in protected-branch CI run `47970707222` (`release/2.1.1`,
  immutable base `v2.1.0` `cdd330f709cca9f47302390799641b986f08e213`).

Preserve all published pins, keep exact-SHA refusal enforced, and require fresh
tag-push CI, immutable artifact verification, and protected-environment approval
for dispatch. Tags, dispatch, publication and live rules remain maintainer
steps; the approved pins do not perform them or skip their remaining gates.

## Anti-patterns

- Do not "fix" the enforcement spec to match a hand-edited tree. It describes
  the flow; the tree is what is wrong.
- Do not cut a release to make a check pass.
- Do not create a stable branch speculatively. `N-M-stable` exists only when a
  released line needs a patch after a newer major has shipped. The one-off
  maintenance exceptions above are explicitly approved security maintenance,
  not speculative branch creation.
