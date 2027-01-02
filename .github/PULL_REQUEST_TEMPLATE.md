<!--
Keep each pull request focused on a single problem, with no unrelated cleanup or reflow.
Nontrivial feature or architecture work needs maintainer scope agreement in a public GitHub issue or discussion.
Small typo and documentation fixes do not need prior approval.
-->

## Summary

State the single problem this pull request addresses and the user-visible outcome.

## Scope and discussion

- Public GitHub issue or discussion link (for example `Fixes #123` or a link to a GitHub Discussion):
- Maintainer scope agreement (required before nontrivial feature or architecture work; small typo/docs fixes exempt):

## Changes

- ...

## Verification

Report the exact commands you ran, their results, your environment (Ruby/Rails versions, OS/container), and any limits
or lanes not run locally (such as the full suite, booted Rails rows, or live backends left to CI).

- **Commands and results:**
- **Environment:**
- **Not run / limits:**

## Checklist

- [ ] Focused on one problem, with no unrelated cleanup or formatting changes
- [ ] Scope agreement (choose one):
  - [ ] Prior maintainer agreement linked above for nontrivial feature or architecture work
  - [ ] Prior agreement not required: outside nontrivial feature/architecture work
    (including ordinary bug fixes and small typo/docs fixes)
- [ ] Tests added or updated for behavior changes
- [ ] `bin/rubocop` and the specs this change reaches pass locally (or limits explained above)
- [ ] Canonical docs and applicable `plugin/skills/` guidance updated if public behavior changed,
  with either `CHANGELOG.md` or a `changelog/<type>_<slug>.md` fragment
