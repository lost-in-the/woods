# Action-specific route dispatch verification (WDS-271)

## Scope and compatibility

Base: `13335ec534617b3db1b687efe68fc41c4083da3f`; branch: `feat/action-dispatch-targets`.
The additive `target_member` identifies an action while preserving the existing route-to-controller unit endpoint.
Owner/source facts come from controller records in the same extracted generation, not cached route reflection objects.
Missing controllers, missing actions, dynamic dispatch and implicit rendering remain explicit resolution states.
These are reflected/static structural facts, not action execution, callback ordering or runtime coverage.
Controller unit JSON `dependents` retains its existing three-key projection; graph/detail readers carry member evidence.
Adopting this feature on a pre-feature published index requires a full `woods:extract`.
Readiness/build fingerprints do not force a rebuild, and controller-only incremental extraction need not populate
`target_member` on unchanged pre-feature route edges; no silent backfill is performed.
Absent `target_member` on legacy edges means **not captured**, never `missing_action` or no action.
Pre-feature writer to new-writer incremental publication (`extract_changed`) remains unverified;
do not infer cross-writer upgrade equivalence from same-writer tests.

## Parent-executed checks

- Focused extractor, graph, published reader, traversal, path and Obsidian specs: 368 examples, zero failures.
- Booted Ruby 3.4.10 / Rails 8.0.5.2 / SQLite integration: 81 examples, zero failures.
- Independent correction regression: two tests / three assertions pass, after two actual assertion failures.
- Ten changed production Ruby files pass RuboCop; diff and added-line-length checks pass.
- Fresh independent source re-review found no remaining scoped blocker.
- Portable and Claude plugin manifest versions are synchronized at 2.4.2; three manifest/skill contract examples pass.
- Post-review member detachment: independent one-test / 44-assertion harness passes after JSON restoration.
  It mutates every returned string for resolved and inherited-gem members through forward and reverse detail readers.
- Latest focused and booted seeds are 28971 and 41859; both runs have zero failures.
  Prior hosted CI below/linked from the PR predates this detachment correction; new-head CI is required.

The independent regressions cover `action_missing` precedence when a matching template also exists,
and refusal to attribute controller action evidence to a same-name service hop.
Repository tests cover typed collisions, reverse paths, JSON reload, method owners, inherited/concern actions,
and same-writer full/incremental equivalence after controller edits.

## Full-suite result and native limitations

The first four-shard run returned 18,493 examples, 127 failures and two pending.
After correcting only native QA configuration and the plugin manifest mismatch,
the full rerun returned 18,493 examples, 31 failures and two pending. This is **not** a green full-suite claim.

The remaining failures were classified as follows:

- Sixteen Puma cases hit native parallel-scratch Unix socket paths of 129/132 bytes against Linux's 108-byte limit.
  Running the unchanged Puma spec directly under the authorized scratch root passes all 16 examples.
- The other 15 failures match the unchanged detached base by exact file and full example description:
  five sanitized CI fixtures cannot locate Bundler 2.6.7 in their isolated gem path;
  eight strict packaging cases and one release packaging case reject native source-readability warnings;
  one hook environment-isolation example fails in both base and candidate.
- The detached-base comparison ran 93 examples and reproduced those exact 15 failures.
  The original reports and programmatic comparison are retained in the task workspace.

No checks were disabled, no source permissions broadened, no Docker guard changed and no dependency versions updated.
The native configuration corrections were an explicit Bundler child PATH, ignored checkout-local bundle path,
and a test-shell-only umask for newly created fixtures.
Hosted CI remains a separate required check on the signed PR head; local baseline comparison does not waive it.

## Actual mounted-host extraction

A fresh native extraction on the isolated `woods-testbed/apps/rails-8.0` host succeeded with 364 units.
Testbed base: `97a1b394565020411be184ee972ef82627ecb9f8`.
The host includes the documented local Console-removal initializer adaptation.
Host: Ruby 3.4.10 / Rails 8.0.0 / SQLite, loading this task's Woods checkout through the external native Gemfile.
Published generation 2 contains 71 primary `route_dispatch` records, all with valid action member shapes:
37 resolved and 34 explicitly unresolved controllers. This count is scoped to primary graph records.
Git enrichment is unavailable because the testbed clone is shallow; this is not a claim of no history.

A real generated example is `DELETE /posts/:id` → `PostsController`, with member:

```json
{
  "kind": "action",
  "name": "destroy",
  "resolution": "resolved",
  "owner": "PostsController",
  "defined_in": "PostsController",
  "file": "app/controllers/posts_controller.rb",
  "line": 40,
  "column": 2
}
```

This extractor change has no new rendered UI; generated index evidence and booted tests are its acceptance artifacts.
No screenshot is presented as proof of an interface that this PR does not change.
No merge, main push, tag, package publication or advisory publication is authorized by this verification.
