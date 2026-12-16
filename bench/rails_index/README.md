# Compare Rails indexing revisions

Run the same driver and generated app against two local copies of Woods.
Use a Rails 8.1 development bundle in each copy.
The benchmark creates a disposable SQLite database and boots one Rails application per process.
It does not need a running host app, embeddings or a GitHub token.

Use two Git checkouts or two unpacked archives with their bundles installed.
Woods checks Git status to identify checkout builds.
Mixing an archive with a checkout adds that work to just one side.
Set `base` and `candidate` to the absolute paths of the two copies and run these commands from the PR checkout.

```bash
driver="$PWD/bench/rails_index.rb"
out=$(mktemp -d)
run_rails_index() (
  cd "$1" || exit 1
  MODELS=30 BUNDLE_GEMFILE=gemfiles/rails_8.1.gemfile bundle exec ruby "$driver"
)
run_rails_index "$base" > "$out/base.json"
run_rails_index "$candidate" > "$out/head.json"
ruby bench/rails_index/compare.rb "$out/base.json" "$out/head.json"
```

Check `extractor` in each JSON record to confirm the loaded code.
Pass additional baseline and candidate pairs to the comparator to get medians.
Alternate execution order while keeping the file arguments in baseline, candidate order.
The two numbers for each metric follow that order.

- Set `PROFILE=1` on both runs to count reflection calls, source reads, Prism parses and SQL notifications.
  Run timing and profiling separately.
  SQL counts include adapter schema work.
  Distinct counts group identical statement text on one connection, without comparing binds.
  They cannot tell you which reads are safe to remove.
  No SQL text leaves the process.
- Set `CONCURRENT=1` on both runs to exercise worker threads.
  Scheduling affects the number of distinct connections that execute a statement.
- `MODELS` adds that many tables, models and controllers to the dummy app.
  Each model belongs to Post and reaches Comment through it.
  The generated controllers have three actions and two scoped filters.

## What a passing comparison covers

Each run measures a full extraction and then an incremental comment edit to Post.
Boot, fixture generation and validation are outside those timings.
The edit changes source without requiring a class reload.
The driver compares the updated index to an independent full extraction with the repository's [comparison rules](../../spec/support/index_comparison.rb).

Across revisions, the comparator checks the graph file digest, unit count, normalized unit contents and flow documents before reporting costs.
The driver replaces the temporary Rails root and recomputes the hash of source containing that root after validating the original hash.
It also checks the published typed edges and callback scopes via IndexReader.

The route example follows a dispatch edge, a **controller-wide** model reference and the model's table.
It does not prove that a particular request issued SQL.
An association and a foreign key between the same tables support the same relationship at table level.
They may use different columns.
Comment belongs to Post without a database constraint and serves as a negative control.

If a fingerprint differs, compare the fixture versions, Rails and Ruby versions, and loaded paths.
Inspect the affected units or flow artifacts before interpreting any speed difference.
This fixture does not exercise networked databases, production traffic or changes during extraction.

The footprint sample sums regular file lengths in the active payload and measures the serialized Post returned by the typed reader, excluding the MCP envelope.
Linux also reports the process high-water RSS in KiB through each phase, including boot and previous phases.
A source read means a `Woods::SourceFile.read` or `read_contained` call.
Several reads of the same path may be intentional verification or use different containment rules.

Normal runs also report manifest timings for models, controllers, database tables and caching when those families ran.
Their times can overlap during concurrent extraction.
They exclude work such as writing and publishing the index, so their sum cannot be used as total time.
