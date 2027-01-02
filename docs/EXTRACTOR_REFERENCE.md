# Woods Extractor Reference

Woods ships **42 extractor classes** producing **47 distinct unit types**: one for each meaningful category of Rails code. This doc covers what each extractor captures, how to configure them, and the shape of the data they produce.

> **Counts explained.** `lib/woods/extractors/` contains 42 extractor classes (each ending in `_extractor.rb`) plus supporting utilities such as `shared_utility_methods`, `shared_dependency_scanner`, `callback_analyzer`, `behavioral_profile`, `route_helper_resolver`, `ast_source_extraction`, `source_nesting`, and `declared_parent`. The 47 unit types comes from some extractors emitting multiple categories, `GraphQLExtractor` alone produces four (`graphql_type`, `graphql_mutation`, `graphql_resolver`, `graphql_query`), `RailsSourceExtractor` produces both `rails_source` and `gem_source`, and `RouteExtractor` produces both `route` and `route_file`. Supporting utilities enrich existing extractors (callback side-effects, behavioral config, AST-based source slicing, nested-namespace resolution) but are not themselves extractors and do not appear in the unit type enumeration. The authoritative mapping is `Woods::Extractor::TYPE_TO_EXTRACTOR_KEY` in `lib/woods/extractor.rb`.

---

## How do extractors work?

### The five phases

A full extraction (`bundle exec rake woods:extract`) runs five phases:

```
Phase 1: Extract    . All 42 extractors run, producing ExtractedUnit objects
Phase 1.5: Dedupe   . Re-derived same-source duplicates are dropped; a same-type identifier still derived from two different files aborts extraction naming both files
Phase 2: Resolve    . Reverse dependency edges are built (A depends on B → B gets a dependent)
Phase 3: Enrich     . Git metadata added (last author, change frequency, recent commits) and copied onto graph nodes
Phase 4: Graph      . PageRank + structural analysis (orphans, hubs, cycles, bridges, cross-database edges)
Phase 5: Write      . One JSON file per unit, _index.json per type, dependency_graph.json, SUMMARY.md
```

### Two discovery strategies

Extractors discover code one of two ways:

| Strategy | How it works | Examples |
|----------|-------------|---------|
| **Class-based** | `ActiveRecord::Base.descendants`, `ApplicationController.descendants`, etc., requires `eager_load!` | ModelExtractor, ControllerExtractor, MailerExtractor |
| **File-based** | Scans conventional directories (`app/services`, `db/migrate`, etc.), more robust for non-AR classes | ServiceExtractor, MigrationExtractor, ViewTemplateExtractor |

Some extractors combine both (e.g., `JobExtractor` scans directories first, then supplements with `ApplicationJob.descendants`).

Discovery is not exhaustive. Woods 2.0.0 does not discover callable standalone
modules under `app/models` through its model/PORO paths. Woods 2.1
[standalone-module support](#poroextractor) addresses that case; conventional
concerns, app modules included by live models and loaded modules that extend
`ActiveSupport::Concern` retain concern ownership.
Dependency scanning also remains partial, including with the source-reference
pass below. A missing unit or edge is not proof of unused code; cross-check the
application source.

### Constant source references

**Included in Woods 2.1.** For Git/path installations,
record the loaded gem path and exact revision; the development version alone
does not establish that this change is installed.

After discovery and deduplication, extraction adds `code_reference` relationships
from every constant-owned unit type to verified, indexed class/module targets.
The callers are models, controllers, services, POROs, library units, concerns,
jobs, mailers, components, view components, GraphQL types, mutations, resolvers
and queries, serializers, decorators, validators, policies, managers and
channels. Which target types a caller may reference is set by
[`source_reference_callers`](CONFIGURATION_REFERENCE.md#source-reference-callers);
by default a GraphQL unit adds no edge to another GraphQL unit. A component a
caller renders or declares as a slot keeps its `render` or `slot` edge alone; a
component the caller only constructs and passes on, compares with `is_a?` or
names as a constant gains a `code_reference` edge (LOS-123), from a component
or any other caller. A caller whose class is not loaded when the pass
runs, such as a GraphQL file in an application without graphql-ruby, publishes
no edge. It parses original Ruby source and attributes reads
to their declaring owner. Ordinary method bodies, singleton methods and callback
blocks participate. Comments, plain strings and declaration names do not establish
references. Rails relationships derived through runtime reflection stay intact.

Resolution respects qualified names and supported lexical/runtime context.
A pending library autoload can supply a target only when its exact registered
constant and absolute file path match the captured library declaration. Woods
does not execute the autoload. Pending namespaces, unverified owner scopes,
mismatched registration paths and non-library autoload targets remain unresolved.
General dynamic constant lookup, uncertain aliases, ambiguous typed identities and
unsupported scopes remain unresolved. In particular, references inside
`class << self` are recorded as candidates but currently skipped during resolution;
ordinary `def self.method` bodies are supported. A source reference does not prove
execution, and an absent edge does not prove there are no callers. The internal cache retains parsed candidates, their scope, and collector skip
reasons; it does not establish complete reference coverage.

**Constant registries.** A literal array or hash of symbols or strings can supply class names to `const_get`,
`constantize` or `safe_constantize`.
For example, `ITEMS.map { |key| Catalog.const_get(key.to_s.camelize) }` can link the registry to `Catalog::Header`.
Woods follows literal collections through iteration, hash lookups, simple local assignments and namespace interpolation.
A `Registry.fetch(key)` or `Registry.resolve(key)` can also supply candidates from a single conventional list like
`ITEMS`.
Only a candidate resolving to an indexed class or module receives a `constant_registry` edge, with static evidence.
The optional `metadata.dynamic_dispatch.roles` array identifies a `registry` or a potential webhook/event `handler`.
A handler hint can explain an empty caller list when application code dispatches by name.

Forward edges and reverse relationships publish together. Incremental extraction
and targeted refresh reconsider cached references when targets appear, disappear
or change resolution, including references in unchanged callers. Larger recorded
dependency sets can increase the incremental blast radius; no separate limit is
applied to these edges. See [source-reference baseline and upgrades](INCREMENTAL_EXTRACTION.md#source-reference-baseline-and-upgrades).

**Development addition, partial #751:** unit JSON also publishes
`metadata.references`, an array of admitted constant-read occurrences. Each entry
has `line`, `column`, `length`, `target`, `target_type`, `kind: "constant"` and
`confidence: "verified"`. Lines are 1-based in the published `source_code`;
columns are 0-based UTF-8 byte offsets and lengths count bytes. Qualified and
rooted constants occupy their whole source span. A value read through a class
(`Kit::Button::VARIANTS`, `::CoreModel::UNSHIPPED`) credits the class (LOS-126):
the path is cut back one segment at a time while it names a value, the first
class or module reached is the target, the span covers that class path as
written, and no `method` is recorded, since the selector is called on the value.
A class or module nested in a unit (`Kit::Button::Icon`) is its own constant
and credits nothing but itself; an absent path still resolves to nothing.
Repeated reads remain separate,
including when an extractor already supplied a dependency edge with `through`.
The target type comes from the typed registry; the existing caller policy and
resolution exclusions still apply.

Projection runs after source-line mapping. It requires byte-identical original
source, a validated `source_line_map`, or exact validated library contributor
ranges. Missing mapping never implies identity. Sliced, generated, scrubbed or
otherwise unproven placement produces no span; commented inlined concern text
is not an additional occurrence. Entries sort by published line and byte column,
then length, target type and target. Pipeline-written units without proven
occurrences publish an empty array. Absence on an older index means unavailable
span metadata, not an empty reference set. See the
[published layout](INDEX_LAYOUT.md#constant-reference-spans) for reader details.

**Static and ambiguous constants (#751).** An occurrence the runtime lookup
cannot verify can still publish a span from its literal spelling. Woods reads the
spelling against the lexical nesting, innermost scope first and then the top
level, and keeps the constant-owned units that declare one of those names under
the caller policy. One candidate is `confidence: "static"` with `target` and
`target_type`. Several (including every type of a runtime target several unit
types share) are `confidence: "ambiguous"` with a `candidates` array of
`{target, target_type}` and no `target`. A runtime target outside the index, an
unverifiable owner and a self-reference publish nothing. Static evidence does not
model lookup through ancestors, and neither confidence adds a dependency edge.

**Declaration spans (#751).** The literal symbol of a class-body association
(`belongs_to`, `has_many`, `has_one`, `has_and_belongs_to_many`), callback
(model callbacks and controller `*_action` filters) or `scope` macro publishes a
span only when the unit's metadata lists the declaration:
- `kind: "association"` points at the reflected target class through the typed
  registry. A polymorphic association publishes nothing.
- `kind: "callback_method"` and `kind: "scope"` point at the declaring unit,
  with `method` naming the method or scope. The method must appear in the
  resolved `callbacks` or `filters` chain, or in `scopes`.
  Runtime reflection confirms an association or a callback.
  A scope span is `verified` only when its `scopes` entry is; otherwise it is `static`.
  A scope under `if false` is listed, so its span is published, `static`.

Coordinates cover the whole `:name` literal. These spans add no edge: the
extractors already publish association relationships. Route helpers, partials and
macros inside concern blocks are not yet covered. Job and mailer references are
ordinary constant spans whose `target_type` is `job` or `mailer`, with the
selector in `method`. This does not establish method-level reverse impact.

**Method table (#752).** Class-based units (models, controllers, services, jobs,
mailers, concerns, POROs, libs and the other constant-owned types) publish
`metadata.methods`: `[{name, kind, line, end_line, visibility, owner}]` in
published `source_code` coordinates, sorted by line.
- `kind` is `instance`, `singleton` (`def self.`, `class << self`, a concern's
  `class_methods do`) or `module_function`.
- `kind` and `visibility` are what Ruby reports for the definition, read from the literal forms without running them.
  - `private`, `protected` and `public`: bare, before a `def`, or after it with symbol, string or array arguments.
  - `private_class_method` and `public_class_method`: before a `def self.` or after it with names.
  - `module_function`: bare, before a `def`, or after the definitions with symbol or string names.
  - A `def` written as the argument of one of these calls is read as a plain `def` at that point, under the
    body's bare `module_function` too, and the call then receives its name and acts on whatever method of that
    name is held: `private_class_method def a` beside an earlier `def self.a` makes `self.a` private and leaves
    the new instance method public.
    Under a bare `module_function`, `private_class_method def x` makes both sides private and `private def x` keeps
    the public singleton copy.
  - `initialize`, `initialize_copy`, `initialize_dup`, `initialize_clone` and `respond_to_missing?` are private
    instance methods even under a bare `public`, as in Ruby; a later `public :initialize` makes one public.
- A `module_function` entry stands for a private instance method and a singleton copy; its `visibility` is the copy's.
  A later `public :name` or `protected :name` splits it into an `instance` and a `singleton` entry.
- A name passed before its definition (Ruby raises) leaves the entry as its definition reads.
- A `def` passed to any other call (`memoize def total`, `memoize private def total`) is read as a plain `def` at
  that point. A `begin` body and its `ensure` are read as run.
  Passed through such calls to a visibility call (`private memoize def total`, `private memoize cache def total`),
  it takes the visibility that call names, as it does when each wrapper returns the name it is given.
  A wrapper that returns something else leaves the method at the visibility in force, and the table cannot see that.
- An entry for a `def` Ruby runs only on one path carries `candidate`; entries without the key are definite.
  - `conditional`: an `if`, `unless`, `elsif` or `else` branch, a modifier (`def x if flag`), a `when` or `in`
    branch of a `case` or its `else`, or a `begin`'s `rescue` or `else`.
  - `block`: a block of a call in the body (`included do`, `Plugin.create do`), which may run elsewhere or never.
  - A candidate sits beside what is already held, and a later definite `def` replaces it.
    A later candidate in the same branch, or in a branch that encloses it, replaces it too.
  - A visibility call on such a path acts on that path's candidates only: those of the branches that enclose it
    or are nested in its own, never another branch's. A bare `private` there lasts to the end of its branch.
    It skips an enclosing branch's candidate that a nested branch around the call redefines on the side the call
    acts on:
    Ruby holds that outer definition only when the nested branch does not run, and then the call does not run either.
  - `module_function :a` makes each alternative of `a` a module function where it stands.
- The table holds the methods Ruby holds once the body has run, one entry per method and side.
  A later definition replaces an earlier one on the same side (`def a` twice keeps the later, with the visibility in
  force where it is written), so a superseded definition has no entry.
  `module_function :a` replaces an earlier `def self.a`; a later `def self.a` or `def a` replaces one side of a
  module function and leaves the other as its own entry.
- `owner` is the lexical class or module, so a concern inlined as a commented
  display block owns its methods at their lines inside the block.
- Methods defined by metaprogramming or on another receiver are absent, and so is a `def self.x` inside
  `class << self`, which Ruby defines on the singleton class's own singleton class.
  So is a `def` in a `class << self` nested in another `class << self` or in a `class_methods do` block: that
  singleton class belongs to another object.
  So is a `def self.x` inside `class_methods do`: the block runs with `self` as the ClassMethods module, so it
  defines a method of that module, which an includer never receives.

**Callback declarations (#817).** Each model callback entry whose method is
declared by exactly one receiverless `before_*`/`after_*`/`around_*` call with
a literal symbol argument carries `declaration: {line, end_line}`: that call's
range in the same published coordinates, inside an inlined concern block when
the concern declares it. `after_{create,update,destroy,save}_commit` count as
the runtime `after_commit`. Procs, framework callbacks and metaprogrammed or
ambiguous declarations have no `declaration`, and neither does any callback of a
source that does not parse.

**Filter declarations (#820).** Each controller filter entry (W-8) declared by
exactly one receiverless `before_action`/`after_action`/`around_action` call
(also `prepend_`/`append_` and the legacy `*_filter` forms) with a literal
symbol argument carries `declaration: {line, end_line}` in the same published
coordinates, matched by the entry's `kind` and name. It sits beside the existing
`line`/`file`, which locate the declaration in the declaring file, possibly an
ancestor's; a filter inherited from another controller's source, a proc, a
`skip_*` call or an ambiguous declaration has no `declaration`.
- Source that does not parse publishes no table: absence means unavailable,
  never "no methods".
- `instance_methods` and `class_methods` are unchanged.
- Superclass methods are not inlined.
A verified span for a module mixed in by a receiverless `include`, `extend` or
`prepend` also carries `mixin` with that call's name (#871), including inside
`included do` blocks. `kind` and `confidence` are unchanged; see
[the layout](INDEX_LAYOUT.md#constant-reference-spans).
The bounded #756 addition publishes optional `method` evidence only for the
immediate syntactic selector on an admitted constant receiver. Bare/argument
constants omit the key. The constant span and typed target stay unchanged;
method existence, runtime dispatch and method-definition ownership are not
verified. See the [selector contract](INDEX_LAYOUT.md#constant-reference-spans)
for direct calls, compound-write exclusions, the shared 4096-byte bound and
upgrade behavior. Method tables and source boundaries remain separate #752 work.
The [frozen-corpus qualification](INDEX_LAYOUT.md#constant-reference-spans)
validated the earlier seven-key producer: 111 spans across 40 units and 1.182258% actual unit-JSON growth,
including empty arrays, below the approximately 15% threshold on that corpus.
That measurement does not qualify the added selector field; its coordinated
testbed oracle and source/artifact payload measurements remain required.

### Identifier naming (source-derived units)

File-based extractors derive an identifier in three steps, first match wins:

1. **Zeitwerk-governed naming.** For a file under a managed autoload path, the expected constant path comes from its owning Rails loader (`main` or `once`), including that loader's inflections, root namespace, collapsed directories and ignored paths. Without loader information, the offline path convention applies. The source must declare exactly the expected constant: `app/services/domain/container/parser.rb` is expected to define `Domain::Container::Parser`. This is what lets a file whose namespaces are written as *classes* (`module Domain; class Container; class Parser`) name the file's own constant instead of the wrapper `Domain::Container`, which every sibling under the same wrapper would otherwise collide with.
2. **Position-aware nesting scan** (`SourceNesting`, the supporting utility above). The first `class` declaration qualified by the namespaces actually open at that position. Compact declarations keep their segments; a helper module nested inside the class and sibling modules that closed earlier do not contribute.

   A compact declaration's first constant is looked up as Ruby looks it up, as far as the source settles it:
   the innermost module's own constant when the file declares it, else an enclosing module of that name.
   `module Billing; class Billing::Invoice` names `Billing::Invoice`.
   Otherwise the declaration stays nested, since a nearer constant may come from another file:
   `class Invoice::Line` inside `module Billing` names `Billing::Invoice::Line`.
   A prefix a superclass supplies also stays nested.
   A leading `::` is absolute.
   `module Billing; class Billing::Invoice` still names `Billing::Invoice`
   when another file declares `Billing::Billing`,
   which is safe on a Zeitwerk-managed path because `billing/invoice.rb` must define `Billing::Invoice`.
   Method table owners, `lookup Owner#method` and the self-map name declarations by the same rule.
3. **Path convention.** Camelize the path under `app/<kind>/` (details vary per extractor).

Unmanaged paths (`lib/` unless configured for autoloading, and configured non-autoload roots) and sources that declare nothing matching the expected constant skip step 1 entirely: the source scan and path convention decide. A namespace file containing only `Acme::VERSION` does not acquire an invented `Acme::Version` declaration.

An inline primary module with a body, such as `module Helpers; def self.call; end; end`, keeps its declared name even when an unmanaged directory suggests another namespace. Namespace-only wrappers containing a single nonempty module retain the nested identity; direct behavior, empty inner modules, and `ClassMethods`/`InstanceMethods` plumbing stop that descent. Empty completed modules before the primary declaration remain namespace preludes. This correction is included in Woods 2.1; run a full extraction after upgrading to replace affected path-derived identities and their source-reference edges.

One-line class declarations retain the same nesting as their multiline forms:
`module Acme; class Error < StandardError; end; end` names `Acme::Error`,
separately from the `Acme` namespace unit. Complete-source parsing keeps
declaration-like text inside strings and heredocs out of identifier selection.
Conditional declarations remain source candidates; this scan does not establish
which branch ran. Method and singleton-class bodies do not supply ordinary
owners. Invalid source keeps the tolerant class scan, while module selection
requires valid syntax. These corrections are also included in Woods 2.1;
re-extract affected indexes in full to replace wrapper identities and restore
their source-reference edges.

Once-loader ownership (#579) is included in Woods 2.1; verify the loaded revision as well as the gem version. It covers declared constants under `config.autoload_lib_once` and other once-managed roots. Direct ownership across both loaders takes precedence over copied-application inference; ambiguous roots and a loader's explicit non-claim remain unmanaged. After upgrading an affected index, run one full extraction before resuming incremental maintenance to replace stale wrapper identifiers. This does not aggregate multiple unmanaged source files reopening the same namespace.

### Method side effects

Model, service, job, PORO, manager, mailer and controller units record what each **public method** of the unit's class does, read from the unit's own file:

```json
"method_effects": {
  "refund!": {
    "analysis_status": "analyzed",
    "jobs_enqueued": ["RefundJob"],
    "mail_sent": [],
    "services_called": [],
    "columns_written": ["status"],
    "events_published": ["ledger.refunded"],
    "external_calls": ["Faraday"],
    "via_method": { "notify": { "mail_sent": ["ReceiptMailer"] } }
  }
}
```

- **Keys.** Instance methods by name, class methods as `self.name`, in source order. Only methods with at least one effect are listed; a unit with none has no `method_effects` key.
- **Status.** `analysis_status` is the callback field of the same name: `analyzed` (the method's text was scanned) or `source_unavailable` (its text could not be read, so the job, mail, service and column families are empty because nothing was looked at, not because nothing was found). A method is never `unsupported`: it always has a definition. An `analyzed` method with no effects is still left out of the map; a `source_unavailable` one is listed. Readers that predate the field see no change to existing keys; treat a missing `analysis_status` as unknown.
- **Families.** Jobs, mailers and services are the classes the unit's edges already name, resolved in the method's lexical scope. `columns_written` is checked against the model's columns, so it is empty outside models. `events_published` lists literal `ActiveSupport::Notifications` names and, in a class that includes Wisper, broadcast symbols. `external_calls` names the HTTP client (`Faraday`, `HTTParty`, `Net::HTTP`, `RestClient`).
- **`via_method`.** Effects of same-class methods the method calls (receiverless, `self.` or `self.class.`), up to three calls away, each under the method whose body holds them. Private methods appear here, never as top-level keys.
- **Controllers.** Actions are skipped: request flows describe them. Other public methods are recorded.
- **Cap.** `method_effects_limit` (default 50) bounds the map per unit; past it the first methods are kept and `method_effects_truncated: true` is set.
- **Edges.** The unit's existing `job_enqueue`, mailer and service edges gain `through`: the public methods that reach the target, sorted and joined with `, ` (`"through": "capture!, refund!"`). Controller actions are named here too. No edge is added or removed, so `dependents` answers are the same for a caller that ignores `through`.
- **Limits.** The reading is static and heuristic, like callback side effects. Calls made through metaprogramming, through another object, from an included concern, or from a block in the class body are not attributed. Nested method definitions and blocks that change `self` to another object do not contribute same-class method effects. Same-line definitions are read from their own source ranges.
  Calls in a lambda or proc body or a `defined?` operand do not run where they are written.
  They add no events, external calls or same-class calls.
  Jobs, mailers and services are read from the method text, so a lambda body still adds those.

### Eager loading

The orchestrator calls `Rails.application.eager_load!` once before extraction begins. If that fails with a `NameError` (common when `app/graphql/` references an uninstalled gem), it falls back to per-directory loading via `EXTRACTION_DIRECTORIES`. This fallback covers the directories that matter for extraction.

### What every extractor returns

Every extractor returns `Array<ExtractedUnit>`. An `ExtractedUnit` is a self-contained snapshot of one code unit with source, metadata, and relationships. See [ExtractedUnit Field Reference](#extractedunit-field-reference) at the bottom of this doc.

**Inheritance edges.** Every class-based unit carries one `:inheritance` dependency edge to its application-defined parent class, whatever its own type: `class Kit::CopyButton < Kit::Button` gives the component `{ type: :component, target: "Kit::Button", via: :inheritance }`, and an STI model, a job under `ApplicationJob`, a service, a PORO, a policy, a serializer, a decorator, a validator, a manager, a library class, a channel and a GraphQL type are linked the same way (`Woods::Extractors::SuperclassDependency`). The parent is the runtime superclass, never a parsed name, and the edge is typed as the unit the parent's own extractor publishes: the runtime families (`ClassFamilies`) first, then the file rule claiming the parent's file. A framework or gem parent records no edge. Nor does a parent no extractor publishes, so the graph never carries an edge to a missing unit: an abstract Active Record base (`ApplicationRecord`) is not a model unit, a ViewComponent preview is not a component unit, and a class under `app/jobs` or `app/serializers` that its extractor does not admit is left alone. A file-based unit gets the edge only when its class is loaded and that file defines it; a same-named class from another file never lends its parent. A library class is the exception, because libraries are autoloaded rather than eager-loaded and are usually still pending autoloads during extraction (#965). When the runtime registers the unit's autoload at its own file, the parent is read from that file's declaration and resolved the way Ruby would: the first segment in the innermost enclosing module that defines it, then at the top level. The parent qualifies when it is a loaded application class or a library pending at its own file. Nothing is loaded to find it. The edge's target is always the parent's constant name, even when the parent overrides `self.name`.

---

### Container attribution

Every application unit carries `metadata.container` (W-9, #759): the runtime
container it belongs to at the C4 container level. The graph node carries its
`kind` as `container`. It is logical, not physical: how many processes run, and
where, is not a Woods concern. The value is a function of the unit's type and
facts its extractor already records, so full and incremental runs agree.

| `kind` | Unit types | Other keys |
|---|---|---|
| `web` | controller, view_template, component, view_component, route, middleware, helper, action_cable_channel, GraphQL types and operations, js_module | none |
| `jobs` | job, scheduled_job, mailer | a job's `queue`; `adapter` only when the job does not use the application's adapter (a class-level `queue_adapter` override, recorded as `metadata.queue_adapter`, or a native Sidekiq worker); a mailer's `delivery` method |
| `database` | model, database_table, database_view | `database` |
| `shared` | concern, service, poro, lib, manager, interactor, serializer, validator, decorator, policy, pundit_policy, state_machine, event | none |
| `tasks` | rake_task | none |

Framework sources, tests, factories, documentation, configuration, migrations,
engines, packages and external consumers carry no container. A job without
`adapter` runs on `background_processing.adapter` of the BehavioralProfile
configuration unit; keeping the application-wide adapter in that one place
means a change to `config.active_job.queue_adapter` never leaves per-job
values stale. A mailer's `delivery` is its `delivery_method`, with the same
staleness as that existing field.

### Source size

Every application unit read from a file under the application root carries
`metadata.source_size` (#810): `lines`, every line of that file, and `loc`, the
lines with anything but whitespace. The graph node carries both as `lines` and
`loc`. The count is of the file, not of the unit. Two units read from one file
carry the same numbers, and a model's inlined concerns are not added.

The units counted are the types that carry a [container](#container-attribution),
except routes, which all point at the routes file. Framework and gem sources,
engines, configuration, migrations, tests and documentation carry no size, so
absence never reads as zero. Neither does a generated class such as an
`async_method` worker: its file is the declaring unit's. With Packwerk packages, `graph_analysis.json`
totals each package's distinct files under `package_sizes`. The numbers are a
function of the file's bytes, so full and incremental runs publish the same values.

### External services

The Gemfile configuration unit carries `metadata.external_services` (#814): the
services whose client gem the Gemfile declares for runtime (no group, `default`
or `production`). Each entry has its `name`, a `category` (payments, storage,
email, messaging, search, monitoring, api) and the declared `gems` as evidence.
A unit whose source calls through a client constant (`Stripe::Charge.create`,
`Aws::S3::Client.new`, `Sentry.capture_exception`) gains an
`external_service` dependency to that service with `via: service_call`, whether
or not the gem is installed, so `dependents` of `Stripe` lists the callers.

The services come from a curated catalog (`Woods::ExternalServices::CATALOG`).
An unknown gem publishes nothing, and a generic HTTP client (Faraday,
`Net::HTTP`) names no service. No URL, credential or configuration value is
read. Both facts are functions of source text, so full and incremental runs
publish the same values.

## Core application extractors

### ModelExtractor

**What it captures:** Every named, non-abstract `ActiveRecord::Base` descendant loaded in the process, except Rails-generated `HABTM_` join classes. A table is not required: a model whose table is missing is still extracted, with `table_exists: false` and empty column metadata. Models a gem or the framework defines are included too (an engine model, and on Rails before 7.1 `ActiveRecord::SchemaMigration` and `ActiveRecord::InternalMetadata`); `origin` says which (below). The source_code is the model's actual Ruby source *plus* all included concerns inlined below it as formatted comment blocks. When the table exists, schema information (columns, types, indexes, foreign keys) is prepended as a header comment.
The indexes and foreign keys are read from the model's own database.
Model and table extractors share successful index and foreign key reads within a run.
They reuse a read only for the same connection pool and table.
A new run starts with fresh reads.
If the schema changes during extraction, rerun after the migration finishes.
A section whose read fails says `unknown (could not be read)` instead of being left out.
A model whose database cannot be reached at all is not extracted.
The manifest's [`schema_readability`](PUBLISHED_INDEX.md#manifest-schema-readability) records that database as `unreachable`,
or as `empty` when it holds no tables.

**Key details:**
- Uses `ActiveRecord::Base.descendants` for discovery (runtime introspection, not static parsing)
- `metadata.origin` (#995) says who defines the model class: `app`, `framework`, `gem` or `unknown`, by the same rules as callback `origin` (`Woods::Extractors::SourceOrigin`). It is read from the file that **first defined the class's constant** (`Module#const_source_location`), not from `file_path`:
  - A gem model the application reopens keeps `origin: gem`, while its `file_path` names the application file (for example `app/models/catalog_kit/item.rb`). `file_path` says where Woods read the source; `origin` says who wrote the class. The reverse, an application model a gem file reopens, stays `app`. A file under `app/` that fully replaces a gem model, so the gem's file never loads, defines the constant first and reads `app`.
  - Files under `vendor/` follow `SourceOrigin` as is: an installed-gem layout (`…/gems/<name>-<version>/…`) is `gem`; any other file there is `unknown`.
  - `unknown` also covers a class Ruby has no source site for, a class whose name now resolves to a different class (one a reload replaced), and a name any of whose segments is a pending autoload. Ruby reports an unloaded autoload at the `autoload` call (Zeitwerk's own file), so it is never read as an origin, and Woods never loads code to decide.
  - Load order matters only for reopenings: whichever file defines the constant first wins.
  - `origin` is metadata only. No model is hidden or dropped because of it; `unknown` models stay published. Readers that predate the field see no change to existing keys; treat a missing `origin` as unknown.
- Named, source-defined app model mixins (for example `Card::Pinnable` in `app/models/card/pinnable.rb`) resolve through runtime source locations, with conventional concern paths as fallbacks. Included mixins also receive `:concern` units, so their actual files map to the includer through dependency edges. Gem-owned modules stay outside this discovery. Conventional concern files retain their existing identity even when nested helpers share the same file. Outside those directories, each included runtime mixin receives its own concern identity even when several share a source file; editing that file refreshes every includer.
- Inlines concerns: all `include FooConcern` references are resolved and the concern source is appended to `source_code`. Inlined concerns are recorded in `metadata[:inlined_concerns]` by full constant name (`Canopy::MoneyColumns`), the same string as the concern unit's identifier and its `include` edge target
- Association targets are recorded without a leading `::`. A polymorphic `belongs_to`, or a `through` association whose source is polymorphic, names an interface, not a constant: its name, and every `as:` name, is listed in `metadata[:polymorphic_interfaces]`, and a `polymorphic_interface` edge is emitted only when the application defines a constant of that name. An `extend` edge to a `ClassMethods` module targets the module that owns it. A module whose `ClassMethods` a live model extends receives a `concern` unit wherever the application declares it, including a file under `config/initializers/`. A module with behavior that a `config/initializers/` file canonically declares receives a `concern` unit whichever class mixes it in. A class defined in an initializer is not indexed; only modules are. Association targets name the class the reflection resolves to (`class_name: "PlanLink"` on `Pricing::Model` targets `Pricing::PlanLink`).
- Reads Rails' per-event callback chains (`_save_callbacks`, `_create_callbacks`, and the other lifecycle events), preserving each chain's order and each entry's `kind`, filter and conditions. The public `type` combines kind and event, such as `before_save` or `after_create`; Rails' separate `before_commit` event is reported as `before_commit`, not `before_before_commit`. `callback_count` equals the emitted callback list's length. The list includes framework-registered callbacks; it is runtime metadata, not an application-only filter or a cross-event execution trace. Regenerate the index after upgrading to pick up corrected callback metadata.
- Proc/lambda filters, including Rails-generated association callbacks, use stable source-site labels in both metadata and callback chunks: `#<Proc app/models/post.rb:12>` (or `lambda`). The site is machine-independent (`Woods::Extractors::SourceOrigin`): an application file is relative to `Rails.root`; a gem file is named by its gem directory, so the lambda `dependent: :destroy` registers reads `#<lambda activerecord-7.1.6/lib/active_record/associations/builder/association.rb:93>` on every machine (`rails-<sha>/…` for a Bundler git checkout, and a `path:` gem by its loaded spec's name and version); a standard-library file is `ruby/<path>`; any other file keeps only its basename as `external/<basename>`; native procs use `native`. No absolute path is ever published. Rails 6's numeric filter identity is resolved through `raw_filter`. These labels describe location and callable kind, not captured closure state; callbacks are never executed. Model condition labels retain their existing format.
- Default callback-object representations omit process addresses: an instance becomes `#<CleanupCallback>`, an anonymous class becomes `#<Class>`, and its instance becomes `#<#<Class>>`. Anonymous namespace prefixes are normalized too (for example, `#<Module>::CleanupCallback`). Named classes and custom `to_s` labels retain their text. These labels do not distinguish arbitrary object state; separate registered callbacks remain separate entries even when their descriptive labels match. Controller object-filter formatting is unchanged.
- Each callback also carries `analysis_status`, saying whether its empty `side_effects` mean "none found" or "not read": `analyzed` (the method was found and scanned), `unsupported` (no method definition to read: a proc, a lambda, or a method the source does not define) or `source_unavailable` (the method was found but its text could not be read). The last two carry the same empty `side_effects` shape as before. Jobs, services and mailers in `side_effects` are named in the method's lexical scope, as the unit's dependency edges are. Readers that predate the field see no change to existing keys; treat a missing `analysis_status` as unknown.
- The body read for a symbol callback is the one Ruby dispatches to for the model.
  Its `instance_method(name).source_location` is placed in the model file or an inlined concern; that def is read.
  Several defs of the name on that line are told apart by the column Ruby compiled the method at.
  That column is the `code_location` of the method's `RubyVM::InstructionSequence`.
  A Ruby without one falls back to the owner Ruby reports, then to the last def of one statement list.
  Defs of one owner in exclusive branches on one line (`if c then def a … else def a … end`) are then `unsupported`.
  So a method redefined later in the class, or overridden by a prepended module, is read where Ruby defines it.
  When that body calls `super`, the body `super` reaches is read as well, its operations after the first body's.
  A body outside the model file and its concerns is `unsupported`, such as an inherited STI method or a `define_method`.
  No same-named definition stands in for it.
- `origin` says who wrote the callback, which `analysis_status` does not (an application proc and a framework autosave callback both read `unsupported`): `app` (defined under `Rails.root`, a concern under `app/` included), `framework` (one of the Rails gems: railties, activerecord, activemodel, activesupport, actionpack, activestorage, actiontext, activejob, actionmailer, actionview, actioncable, actionmailbox, or a git checkout of `rails`), `gem` (any other bundled gem, the Ruby standard library included) or `unknown` (no source location: a native method, a string filter, a method the class does not define, or a file none of the above claims). A proc is placed by its `source_location`; a symbol by the owner of the method it names on the model (`klass.instance_method(name).source_location`), so `autosave_associated_records_for_*` is `framework` and a method a concern under `app/models/concerns/` defines is `app`; a callback object by its class's definition site. Nothing is called. Readers that predate the field see no change to existing keys; treat a missing `origin` as unknown.
- Direct Proc/lambda validation option values (for example inclusion/exclusion membership or message callables) use the same stable kind/source-site labels without execution. Validation order and duplicates, condition formats (`if`, `unless`, `on`), and non-Proc values are unchanged. Nested arrays/hashes are not recursively normalized, and labels do not serialize captured closure state. Run a full extraction after upgrading to refresh retained validation metadata; the stored schema is unchanged.
- Callback side-effects are analyzed via `CallbackAnalyzer`: detects columns written (`self.col =`), jobs enqueued (`perform_later`), and services called
- A callback's `on:` scope (W-5, #755) is published as `conditions.on` (`["create"]`, `["create", "update"]`), read from the lambda Rails generates for `after_commit ..., on:` and `before_validation ..., on:` without calling it. Those generated lambdas are no longer listed under `conditions.if`; an application's own `if:` lambda stays there. `trace_flow` reads this scope for model event entries (see the MCP cookbook)
- Reflects model class and instance methods after reading the schema, so Rails schema-loading optimizations produce the same method metadata in cold and warmed runs. Application-defined constructors remain visible; Rails versions that install an optimized singleton `new` during schema loading consistently include it in `class_methods`.
- `metadata[:attribute_writers]` lists every attribute an instance accepts through a public writer, without the `=`. It is read from `public_instance_methods`, minus what `ActiveRecord::Base` itself defines, together with `attribute_names` and `attribute_aliases`. Unlike `instance_methods` (`instance_methods(false)`), it also covers writers from concerns and other modules: `has_secure_password`, nested attributes, store accessors, and association and collection-id writers. Attribute names count whether or not Rails has generated their methods yet, so cold and warmed runs agree.
- Automatically skips HABTM join models and anonymous classes
- `scopes` lists each `scope` call written inside the model's own class declaration as `{ name, source, confidence }`.
  That includes a call inside one of its method bodies.
  A call in another class's body, such as a model nested in the same file, is that model's and appears on its unit.
  If no declaration in the file spells the model's name (`class Shop::Order` in `module Shop`), all stay `static`.
  `confidence` is `verified` when the live class answers the name as an Active Record scope of its own.
  That means a class method on the model's singleton class, defined at Active Record's scope definition site.
  It must also not be a scope an enum generates; nothing is called.
  An enum defines `V` and `not_V` for every value or, with `scopes: false`, for none.
  From Rails 6.1 a value that is not a Ruby name (`in-progress`) also defines its alias (`in_progress`).
  So a name counts as the enum's only when its whole family, of values or of aliases, answers as scopes.
  An explicit `scope :basic` beside `enum ..., scopes: false` is `verified`.
  It reads `static` when every value and its `not_` form are declared explicitly too.
  It also reads `static` when it overrides the scope an enum defined.
  Every other entry is `static`: dead code, a method body that never ran, a same-named class method, or a regex read.
  The live check asks whether the class answers the name, not which call defined it.
  So a call in a class method that runs during boot is `verified`.
  So is a dead declaration when a concern defines a live scope of the same name.
- Chunks every model into semantic sections: `:summary`, `:associations`, `:callbacks`, `:validations`, `:scopes`, `:methods`
- **Runtime-generated method detection:** Because extraction runs inside a booted Rails process, `instance_methods(false)` captures every method Rails generates dynamically, enum predicates (`status_active?`, `status_pending?`), association builders (`build_profile`, `create_line_item!`), attribute accessors, and dynamically registered scopes. Static analysis tools cannot see these methods because they only exist after Rails processes the DSL declarations at boot time
- `metadata[:virtual_attributes]` lists sorted Active Record attribute names that are not table columns.
  It is empty when there is no table or Woods cannot read the attribute names or columns.
- `metadata[:stored_attributes]` maps store names to sorted, unique accessor names from Rails'
  `store` and `store_accessor` declarations.
  Both store and accessor names are strings; the map is empty when there are no reported mappings.
- `metadata[:active_storage_attachments]` combines Rails' attachment reflections with a source scan for
  `has_one_attached` and `has_many_attached` declarations.
  Reflection can capture attachments inherited from a parent class or defined in an included concern.
  Each entry has `name` and `type`, and a matching name and type appear only once.
  A source-only match does not prove Rails registered the attachment.
- `metadata[:foreign_keys]` entries always include `from_table`, `to_table`, and `column`.
  The optional fields are strings when emitted:
  - `primary_key` is omitted when the reader is unavailable or returns `nil`, an empty string, or the default `id`.
  - `on_delete`, `on_update`, and `deferrable` are omitted when their reader is unavailable or returns `nil` or `false`.
- **Database partition (multi-DB apps).** `metadata[:database]` is `klass.connection_db_config.name`
  (Rails 6.1+; `nil` on 6.0).
  Because reflection climbs to the abstract class that declared `connects_to`, a concrete model that only inherits
  its connection still reports the right database.
  Each association entry carries `from_db`, `to_db`, `through_db` (the `has_many :through` join model's database,
  guarded the same way and `nil` for a plain association), and `disable_joins`.
  The target table's owning database is resolved by the graph-level `cross_database_edges` report
  (see [Internals](INTERNALS.md#graphanalyzer-structural-metrics)), not stored per model.
  That report never picks an owner living in the foreign key's own source database, even when another database also
  claims the table; only when every owner sits elsewhere, across more than one database, does it come back
  ambiguous rather than guessing.
  The graph node carries `database`, `table`, and `foreign_key_tables`, and association edges carry `through`,
  `through_db`, and `disable_joins`.
  `consolidate_dependencies` keeps the first edge per `[type, target]`, so a model with two associations to the same
  target keeps only the first edge's `through`/`through_db`/`disable_joins`.

**Multi-database configuration Woods reads.** Woods needs nothing beyond the Rails configuration the app already has. Both shapes below produce `metadata[:database]` values of `primary` and `analytics`.

MySQL:

```yaml
# config/database.yml
production:
  primary:
    adapter: mysql2
    database: shop_production
  analytics:
    adapter: mysql2
    database: shop_analytics_production
    migrations_paths: db/analytics_migrate
```

PostgreSQL:

```yaml
# config/database.yml
production:
  primary:
    adapter: postgresql
    database: shop_production
  analytics:
    adapter: postgresql
    database: shop_analytics_production
    migrations_paths: db/analytics_migrate
```

```ruby
# app/models/analytics_record.rb
class AnalyticsRecord < ApplicationRecord
  self.abstract_class = true
  connects_to database: { writing: :analytics, reading: :analytics }
end

class PageView < AnalyticsRecord; end   # metadata[:database] => "analytics"
```

**Edge cases:**
- Application-owned `abstract_class = true` ActiveRecord bases under
  `Rails.root` (such as `ApplicationRecord` and custom shard/analytics bases)
  are extracted as `model` units with `metadata.abstract_class: true` (Woods
  2.2), skipping table/column/index/FK introspection while emitting
  `:inheritance` edges from their concrete subclasses; schema/ERD consumers
  ignore `abstract_class: true` models when checking for missing tables.
- Active namespace-holder `.rb` files (`module Foo; end` with no methods or
  constants) are published in `dependency_graph.json` under `namespace_files`
  whenever an active `Foo::*` identifier or a graph node with explicit
  `namespace: "Foo"` exists, without inflating `poro` counts (Woods 2.2).
- STI subclasses are extracted separately from their parent (each has its own identifier)
- `callback.options` was removed in Rails 4.2, the extractor uses `@if`/`@unless` ivars and ActionFilter duck-typing to extract `:only`/`:except` action lists
- AR-generated internal methods (like `autosave_associated_records_for_comments`) are filtered by a single combined regex to avoid noise

**Example output (abbreviated):**

```json
{
  "type": "model",
  "identifier": "Order",
  "file_path": "app/models/order.rb",
  "namespace": null,
  "source_code": "# == Schema Information\n# id :bigint\n# user_id :bigint\n# status :string\n# total_cents :integer\n#\nclass Order < ApplicationRecord\n  belongs_to :user\n  has_many :line_items\n  ...\nend\n\n# ┌───────────────────────────────────────────────────────────────────┐\n# │ Included from: Auditable                                          │\n# └───────────────────────────────────────────────────────────────────┘\n#   module Auditable\n#     ...\n#   end\n# ──────────────────────── End Auditable ────────────────────────────",
  "metadata": {
    "database": "primary",
    "associations": [
      { "type": "belongs_to", "name": "user", "target": "User", "from_db": "primary", "to_db": "primary", "disable_joins": false },
      { "type": "has_many", "name": "line_items", "target": "LineItem" }
    ],
    "callbacks": [
      { "type": "before_save", "filter": "calculate_total", "origin": "app", "kind": "before", "conditions": {}, "analysis_status": "analyzed",
        "side_effects": { "columns_written": ["total_cents"], "jobs_enqueued": [], "services_called": [], "mailers_triggered": [], "database_reads": [], "operations": [] } },
      { "type": "after_commit", "filter": "send_confirmation_email", "origin": "app", "kind": "after", "conditions": {}, "analysis_status": "analyzed",
        "side_effects": { "columns_written": [], "jobs_enqueued": ["OrderConfirmationJob"], "services_called": [], "mailers_triggered": ["OrderMailer"], "database_reads": [], "operations": [] } },
      { "type": "after_save", "filter": "autosave_associated_records_for_line_items", "origin": "framework", "kind": "after", "conditions": {}, "analysis_status": "unsupported",
        "side_effects": { "columns_written": [], "jobs_enqueued": [], "services_called": [], "mailers_triggered": [], "database_reads": [], "operations": [] } }
    ],
    "validations": [
      { "attribute": "status", "type": "inclusion", "options": { "in": ["pending", "paid", "shipped"] }, "conditions": {} }
    ],
    "inlined_concerns": ["Auditable"]
  },
  "dependencies": [
    { "type": "model", "target": "User", "via": "belongs_to" },
    { "type": "model", "target": "LineItem", "via": "has_many" }
  ]
}
```

---

### ControllerExtractor

**What it captures:** Every app-defined `ActionController::Base`, `ActionController::API` and `ActionController::Metal` descendant. Route context is prepended to the source, each controller gets a header block showing which HTTP verb + path maps to each action. Before/after filter chains are resolved per action.

**Key details:**
- Discovers controllers via the descendants of `ActionController::Base`, `ActionController::API` and `ActionController::Metal` (each when present), keeping classes whose source file is application source
- Builds a routes map from `Rails.application.routes` at initialization time
- Route context is inlined in `source_code` as a comment header, not just in metadata
- Chunks per-action: each admitted action (exactly `metadata.actions`) becomes a `:action` chunk with its applicable filters and route. An action with no `def` body (a public `attr_reader`, or a method a DSL defines from its own file) gets a chunk holding the line Ruby reports as its definition site, with `metadata.declaration_line`
- Metadata includes permitted params (strong parameters), response formats, and applied filters per action
- `action_facts` (W-7) records, for each admitted action, what its body and the filters that run before it say, read from the syntax tree: `assigns` (`{ ivar, line, method, file }`, including those a before or around filter makes, attributed to the filter and its file), `params` (`{ key, line, permitted, method, file }`, a call to a permitted-params method recorded with `permitted: true` and `via:`), `renders` (`{ template | partial (with locals) | format | head | object, line, status }`, plus `{ template, implicit: true }` when the body neither renders, redirects nor heads), `redirects` (`{ target, line }`, the target as written) and `formats` (the `respond_to` block's formats). A filter applies when its `applies_to` (below, W-8) includes the action, so stacked `only` scopes from a `skip_before_action` intersect as Rails runs them; `if:`/`unless:` conditions are not evaluated, proc filters and bodies outside the application are skipped, and helpers the action calls are not followed
- `filters` (W-8) lists `_process_action_callbacks` in chain order. Each entry keeps its declared evidence (`kind`, `filter`, sorted `only`/`except`, `if`/`unless` labels, and the declaring `file`/`line` when application source shows it) and adds `origin`, `owner`, `applies_to` and `applicability`. `origin` is who wrote the filter, as the model callbacks' field of the same name: `app`, `framework`, `gem` or `unknown`, a symbol by the owner of the method it names on the controller (`authenticate_user!` from Devise is `gem`, `verify_authenticity_token` is `framework`) and a proc by its source; `owner` stays the application class or concern whose chain declares it. Action chunks' `filters` carry the same `origin`. `applies_to` is the subset of `metadata.actions` (in that order) that the runtime `only`/`except` scopes admit, read from ActionFilter's action set (the closed-over set on Rails 6.0, which has no ActionFilter), so inherited and concern-supplied filters and `skip_before_action ..., only:` resolve as Rails runs them. `applicability` is `resolved` when no other condition applies, or `conditional` when an `if:`/`unless:` method, proc or string also decides the filter; Woods never evaluates it, so a conditional filter's `applies_to` lists the actions it can run on. `owner` is the class or concern whose application source declares the filter: the class in whose chain the callback first appears, or a module that class includes (a proc filter by its own source file). A callback that `skip_before_action` rebuilt is traced to the declaration it replaced; a filter no application source declares (a gem concern, or a macro such as `protect_from_forgery`) is owned by the class whose chain gained it. The filters applying to one action are the entries whose `applies_to` includes it, in array order
  When a `skip_before_action` stacks a second scope on a filter, `only` lists the actions every `only` scope names
  (an empty list when they share none) and `except` joins the `except` scopes, as Rails evaluates them.
  The declaring `line` is the last unconditional declaration of that kind and name in the nearest source that
  declares it (declaring a filter again replaces the earlier callback), and `file`/`line` are omitted when any
  declaration of that kind and name in that source is conditional or deferred so Woods never points at an
  inactive branch.
- Facts bind to the runtime method's original name and exact source line; an alias keeps the dispatched action's implicit template. A line containing multiple definitions, a block/lambda opening, or a recognized generated-method declaration is ambiguous: Ruby can report that line for a renamed Proc-backed method installed elsewhere. Facts for such source sites are omitted, including compact real methods sharing those lines; `actions` remains unchanged. String-evaluated definitions with synthetic source locations are outside this static attribution contract. Nested definitions and foreign receiver eval/exec bodies do not supply action facts. Explicit `self` calls are recognized, splatted params keys remain unresolved, and dynamic template/partial targets retain their expression under `object` rather than inventing a path. Literal integer response statuses remain integers under `status` and strings under `head`.
- `render RowComponent.new` in a controller produces a `render` edge to the component unit the running app reaches, resolved from the controller's lexical scope as [PhlexExtractor](#phlexextractor) describes for rendered constants (Kit calls and slots do not apply to a controller). A render that names no component class is listed in `metadata.unresolved_renders`; a gem's component in `metadata.external_renders`; neither produces an edge
- `actions` comes from Rails' `action_methods`, keeping only methods whose body is application source (gem DSL methods such as `define_method` readers are excluded) and never setters. A method the controller defines in its own file is an action whether or not it is routed; any other method (from an included or prepended module, a base controller, or a DSL that defines it onto the class from another file) counts only when a route reaches it on this controller. `action_sources` records each action's owner, the indexed unit holding its body (`defined_in`), and its `file` (relative to `Rails.root`) and `line`. An action whose body lives in another unit adds a `:action_source` edge to that unit, every controller has an `:inheritance` edge to an app-defined parent controller, and an inherited action's flow is assembled from that body with this controller's own before filters
  - A flow reads the body `action_sources` names, even when the controller also defines the action.
  - The entry's `column` is the byte column at which the compiled `def` starts on that line, read from the method's
    instruction sequence, and nil for a body no `def` compiled (a `define_method` block).
    The key is absent on a Ruby that does not report it.
  - A body is the definition starting at the recorded `column` on the recorded `line`, even a lone one.
    That tells apart definitions in exclusive branches of one line (`if`/`else`, a ternary, `case`, `&&`/`||`,
    a modifier `if`, `rescue`). With no definition there, or a nil `column`, the flow has no body.
  - Without a `column` (an index written before it), a lone definition on the line is the body.
    Of several, those the recorded `owner` holds count; of those, the last is the body only when they are
    statements of one list, since a later definition replaces an earlier one, even on the same line.
    In any other arrangement the flow has no body: which one Ruby installed depends on the branch it took.
  - An action whose body no indexed unit holds has no body in its flow, only its filters.
  - Each `super` call in a body continues, where Ruby makes it, into the definition `super_source` names.
    It sits in statement order, inside the branch or transaction that holds the call.
    A call in another call's receiver or arguments (`render json: super`) continues before that call.
    Operations of a block passed to `super` follow it, though they run only if that definition yields.
    That entry key records the next definition Ruby looks up (`super_method`, one hop): `owner`, `defined_in`,
    `file`, `line` and `column`, with `defined_in`, `file` and `line` nil, and no `column`, when its body is not
    application source.
    The key is absent when Ruby has no next definition.
  - Without a `super_source` an indexed unit holds, the flow stops at the call.
    It shows a `dynamic_dispatch` operation with `method: "super"` and no `target`.
- `inherited_gem_actions` records each routed action Rails dispatches to a gem-defined body (inherited from a gem superclass, mixed in from a gem module, or defined by a gem DSL) as `{ action => { owner: } }`. These are not admitted to `actions`, get no chunk and no flow, and add no edge; a route to one is not reported as `missing_action`
- `action_missing: true` is present only when the controller responds to `action_missing` (defined on it, privately, or inherited). Rails dispatches every routed action to it, so none of that controller's routes is reported as `missing_action`
- `routes_without_action` lists, sorted, the routed actions of the controller that nothing answers.
  `resources :things` draws seven routes, and a controller defining `create`, `show` and `update` reads
  `routes_without_action: [destroy, edit, index, new]`.
  The MCP `lookup` tool adds it after `routes` when it reads a controller unit, and only when the list is not empty.
  When the list is empty the key is absent, even if a unit file carries one, and no text format prints it.
  The text formats also mark each such action in `routes` as `destroy (no action)`.
  It is the `missing_action` verdict of `graph_analysis`' `unresolvable_routes`, read from the same generation.
  An action with a method (its own, inherited or gem-defined), an implicit template or `action_missing` is not listed.
  It is not stored in the unit JSON: whether a template serves an action is a fact of the graph,
  and a controller is not re-extracted when a template beside it is added or removed, so a stored list would go stale.
  A reader of the unit files derives it from `graph_analysis.json` (`Woods::MCP::RoutesWithoutAction.annotate`)
- Inline callbacks use stable source-site labels in filter metadata, controller annotations and action chunks: `#<Proc app/controllers/posts_controller.rb:12>` (or `lambda`). The controller filter metadata and annotations use the same labels for `if`/`unless` procs. App paths are relative to `Rails.root`; a gem's file is named by its gem directory (`#<Proc devise-4.9.4/lib/devise/controllers/helpers.rb:7>`), a standard-library file as `ruby/<path>`, any other file as `external/<basename>`, and native procs use `native`, as the model section describes; no absolute path is published. Labels describe the callable location and kind, not captured closure state, and never execute callbacks.
- Route helper resolution accepts every live named controller/action route, including `file_path`, `image_url`, `download_path`, and `root_path`. Unknown filesystem/asset helpers produce no edge; matching names are conservative source references, not proof a call executes.
- Extracts `redirect_to` navigation edges: named route helpers (`posts_path`, `users_url`) are resolved to controller targets via `RouteHelperResolver`, producing `:redirect_to` dependency edges (gated by `extract_navigation_edges` config)
- `route_helper_references` (woods#795) keeps every helper behind those edges: `{ helper, route_name, controller, action, verb, path, via }`, one per distinct helper and via, ordered by helper. A navigation edge stays one per target controller; the references say which helper and action the unit uses. Controllers, mailers, Phlex and ViewComponent components and view templates publish it (`[]` when the unit calls none) whenever `extract_navigation_edges` is on, and omit it when it is off. Like the edges, it is re-extracted with the route consumers when routes change

**Edge cases:**
- API-only controllers (`ActionController::API` descendants) are included when the gem is present
- `metadata.parent_class` is the runtime superclass name (`ApplicationController`, `ActionController::Metal`, or a gem controller such as `Rails::WelcomeController`)
- Controllers built on `ActionController::Metal` alone carry `metadata.metal: true` (every other controller carries `false`). Their actions follow the same admission rule; a Metal controller without a callbacks module has an empty filter chain, and the ancestor list stops at `ActionController::Metal`
- Controllers with no corresponding routes still get extracted (they may be base classes)
- Lists derived from reflection are sorted so repeat extractions are byte-identical: `actions`, the keys of `action_sources`, `inherited_gem_actions` and `routes`, filter `only`/`except` lists, action chunks, and included concerns. The filter chain keeps execution order, `ancestors` keeps superclass order, and each action's routes keep route-table order

**Example output (abbreviated):**

```json
{
  "type": "controller",
  "identifier": "OrdersController",
  "metadata": {
    "actions": ["index", "show", "create", "update"],
    "routes": [
      { "verb": "GET", "path": "/orders", "action": "index" },
      { "verb": "POST", "path": "/orders", "action": "create" }
    ],
    "filters": {
      "before": ["authenticate_user!", "set_order"],
      "after": ["track_event"]
    }
  }
}
```

---

### ServiceExtractor

**What it captures:** Service objects, interactors, operations, commands, and use cases, the "business logic layer." Discovers them by scanning conventional directories for Ruby files.

**Key details:**
- Scans: `app/services`, `app/interactors`, `app/operations`, `app/commands`, `app/use_cases`
- Extracts public entry points (`call`, `perform`, `execute`, `run`), custom error classes, and dependency references
- File-based discovery (not class introspection), so it catches services with non-standard superclasses
- `initialize_params` describes declared names, default presence and keyword status from Ruby syntax. Nested/comma-bearing defaults are not evaluated or treated as parameters; named rest, keyword-rest and block parameters retain their names. Anonymous forwarding has no name to report; malformed source produces an empty parameter list.
- `state_access` (present only when non-empty) captures syntactic `initialize_ivars` plus static method-name
  candidates (`initialize_read_candidates`, `transaction_candidates`, `lock_candidates`, `reload_candidates`,
  `read_shape_candidates` split into `point_lookup` vs `scan_or_aggregate`, and
  `callback_bypassing_write_candidates` such as `update_all`, `delete_all`, `insert_all`, `upsert_all`, and
  `update_column`, excluding `update_attribute` which runs callbacks). Because receivers are not type-resolved,
  `*_candidates` entries are static sightings rather than proof of a database query or lock (for example,
  plain-Ruby `items.count` appears under `read_shape_candidates`).

**Example output (abbreviated):**

```json
{
  "type": "service",
  "identifier": "CheckoutService",
  "metadata": {
    "entry_points": ["call"],
    "custom_errors": ["CheckoutService::PaymentFailedError"],
    "dependencies": ["Order", "PaymentProcessor"]
  }
}
```

---

### JobExtractor

**What it captures:** ActiveJob workers and Sidekiq workers. Scans job directories, then supplements with `ApplicationJob.descendants` for anything discovered at runtime but not found via files.

**Key details:**
- Scans: `app/jobs`, `app/workers`, `app/sidekiq`
- Extracts queue name, retry configuration, concurrency options, perform method arguments, and callbacks
- Resilience facts (W-4, #754) are always present: `retry_on` and `discard_on` (exception names), `rescue_from` (handlers), `around_perform` (`{ method, block, declared_in }`) and `rescue_handlers`, every handler in the order Rails registered it (`{ kind, exceptions, declared_in }` plus `wait`, `attempts`, `queue`, `priority`, `jitter` and `block` for `retry_on`, `block` for `discard_on`, `with` or `block` for `rescue_from`). With the job class loaded, `resilience_source` is `runtime`: the facts come from the class's `rescue_handlers` and `_perform_callbacks`, so declarations inherited from `ApplicationJob` or added by a concern count, each with the class that declared it, and framework callbacks are left out. Options are read from the handler's closure, never by calling it. Without the class they come from the class body's calls (`resilience_source: static`). A comment or string that mentions `retry_on` is never a declaration. An empty `retry_on` is the "job without retry" fact
- File-discovered jobs read queue metadata from source. Runtime `queue_name` supplements only class-discovered jobs, such as nested jobs outside the job directories; a file-discovered `queue_as Settings::QUEUE` can therefore retain a `null` queue even after refresh.
- `perform_params` uses the same syntax-aware signature parsing as service initializers and preserves its `name`, `splat` (`single`/`double`/null), and `has_default` fields. Keyword defaults do not invent additional argument names.
- Records what triggers this job (reverse lookup via dependency graph after extraction)
- Supports both ActiveJob and Sidekiq native workers
- Records `state_access` (when non-empty) with the same syntactic `initialize_ivars` and static method-name
  candidates (`*_candidates`) as `ServiceExtractor`.
- **Generated job classes (included in Woods 2.2).** A class macro can build a job with `Class.new` and bind it with `const_set`, so `Widget::SyncNowWorker` exists at runtime with no declaration in any file. Such a class becomes a job unit when its generator is application code:

  | Field | Value |
  |---|---|
  | `file_path` | The file that calls the generator (`app/models/widget.rb`). |
  | `source_code` | The job banner plus the declaring line(s) only (`async_method :sync_now`), up to the call's arguments. A block body and the generator's body are left out. |
  | `metadata.generated` | `true` |
  | `metadata.generated_by` | The generator method's name (`async_method`), or `null` when the binding line names none. |
  | `job_type`, `queue`, `sidekiq_options`, `perform_params`, `parent_class` | Read from the runtime class. A queue computed by a block is `null`. |

  The declaring line is found in the file of the constant's owner: a call of the generator whose symbol or string argument spells the leading words of the constant's name (`:sync_now` for `SyncNowWorker`). When no call matches (the macro is called through `send`, or from an included module), `file_path` and `source_code` are the generator's own binding line. A constant assignment (`SyncWorker = Class.new(...)`) is its own declaring line. A class a gem's generator binds gets no unit. The owner keeps its own unit and type; enqueue edges to the generated class (`Widget::SyncNowWorker.perform_async`) resolve to the job unit.

**Example output (abbreviated):**

```json
{
  "type": "job",
  "identifier": "ProcessOrderJob",
  "metadata": {
    "queue": "default",
    "retry_on": ["Stripe::APIError"],
    "perform_args": ["order_id"],
    "adapter": "ActiveJob"
  }
}
```

---

### MailerExtractor

**What it captures:** ActionMailer classes with their mailer actions, defaults, template paths, callbacks, and helper usage.

**Key details:**
- **Included in Woods 2.1:** discovers all app-owned `ActionMailer::Base.descendants`, including parallel abstract bases and direct subclasses even when `ApplicationMailer` exists. An app without ActionMailer contributes no mailer units.
- Discovery and direct extraction accept only mailers backed by an existing app-owned source file, excluding dependency mailers and fabricated convention paths.
- Each mailer action corresponds to an email template, template paths are recorded in metadata. Discovery checks `<action>.html` and `<action>.text` in every engine of `Woods::Extractors::TemplateExtensions::DETECTED` (`.erb`, `.haml`, `.jbuilder`, `.slim`).
- Extracts `default from:`, `layout`, and per-action subject patterns
- `action_facts` (W-7) records each action's assigns (with those of its before and around callbacks), params, redirects and the template `mail` renders (`{ template, mail: true }`, honouring `template_name:` and `template_path:`), in the controller shape above. An action without `mail` receives no implicit mail-template fact; explicit `render` calls are still recorded
- `callbacks` entries carry the same W-8 `owner`, `applies_to` (over the mailer's sorted `actions`) and `applicability` as controller `filters`
- Each `callbacks` entry carries `origin` (`app`, `framework`, `gem`, `unknown`), placed as the model callbacks' field of the same name: a symbol by the owner of the method it names on the mailer, a proc by its source location.
- App-owned parent mailers add an `:inheritance` edge so incremental extraction refreshes child facts when inherited callbacks or their concerns change. Framework parents add no edge. Run a full extraction once to populate this relationship in retained indexes.
- Action names are sorted consistently in metadata, the generated header, template discovery and action chunks. Callback chain order and duplicate registrations are preserved.
- Direct Proc-valued defaults and Proc callback filters use source-location/kind labels without executing them; application paths are relative to `Rails.root`. Default containers, literal strings and non-Proc values retain their existing types. This does not serialize closure captures or recursively normalize arbitrary nested objects.
- Object callback filters use descriptive labels with addresses removed only from Ruby's default representation, including anonymous classes and namespaces. Custom labels and literal hexadecimal text are preserved. Labels do not serialize callback object state, and extraction never invokes callbacks.
- A `_path`/`_url` helper that names a live route records an edge to the controller that route dispatches to (`via: :link_to`), as every navigation edge does. A name with no live route, a keyword label (`base_url: host`), and a method the mailer defines (`def tracking_url`) record no edge. A shorthand keyword with no value (`widgets_path:` followed by `,`, `)`, or `}`) is a call to the helper and records the edge.
- After upgrading, run a full extraction to refresh retained mailer units. Stabilized headers and callable labels can cause a one-time source-hash change; stored index schemas are unchanged.

---

### ConfigurationExtractor

**What it captures:** Rails initializers (`config/initializers/**/*.rb`), environment files (`config/environments/*.rb`), and the Ruby an application boots, seeds and builds from. Also extracts a behavioral profile from the resolved `Rails.application.config` values at runtime.

**Key details:**
- `BehavioralProfile` introspects live config using `respond_to?`/`defined?` guards, a missing config section produces `nil`, not an error
- Captures: asset pipeline config, middleware additions, cache store, logger config, and custom initializer logic
- One unit per config file, plus one special `:behavioral_profile` unit per environment
- `metadata.config_type` names the kind of file:

  | File | `config_type` | Identifier |
  |---|---|---|
  | `config/initializers/**/*.rb` | `initializer` | `initializers/<name>.rb` |
  | `config/environments/*.rb`, `config/environment.rb` | `environment` | `environments/<name>.rb`, `environment.rb` |
  | `config/boot.rb` | `boot` | `boot.rb` |
  | `config/importmap.rb` | `importmap` | `importmap.rb` |
  | `config/deploy.rb`, `config/deploy/**/*.rb` | `deploy` | `deploy.rb`, `deploy/<name>.rb` |
  | `db/seeds.rb`, `db/seeds/**/*.rb` | `seeds` | `db/seeds.rb`, `db/seeds/<name>.rb` |
  | `Gemfile` | `gemfile` | `Gemfile` |
  | `Rakefile` | `rakefile` | `Rakefile` |

- A `Gemfile` unit lists literal `gem` declarations in `metadata.gems`, parsed with Prism without executing the file: `{ name, requirement, groups, source }`. Requirements are strings (multiple constraints joined with `, `) or `null`; groups include enclosing `group` blocks and inline `group`/`groups` options, defaulting to `["default"]`. The source kind is `"path"`, `"git"`, or `null`, including block and per-gem options. Declarations inside `source` blocks are included. Dynamic gem names are omitted and dynamic requirements are `null`. `metadata.gem_references` retains the declared names; gem names produce no dependency edges
- Boot, seed, deploy and root files get the common dependency scan (models, services, jobs, mailers). Initializers and environments keep their service-only scan. Constant targets must resolve to application-owned source; lowercase identifiers and gem-owned constants produce no edge. Every kind gets [`reads_config` edges](#configfileextractor)
- `config/routes.rb` belongs to `RouteExtractor` and `config/application.rb` is the nominal path of the behavioral profile. Other Ruby directly under `config/` (`puma.rb`, for example) is not indexed: `ReloadPolicy` leaves it unclassified so the watch daemon can restart for the helpers its process loaded at boot
- Published source is redacted first: known credential shapes, URL userinfo, private key blocks, a string literal assigned to a credential-named key on the same line, and a generated-looking literal (a long run mixing letters and digits) assigned to a sensitive-named key (`pepper`, `*_salt`, `*_webhook`, `encryption.primary_key`) are replaced by `[REDACTED]`. The same guard covers every unit published from configuration source: `route_file` units, `redirect(...)` targets, `scheduled_job` units built from a schedule file or initializer, and `concern` units declared in an initializer. Redaction is best-effort; a credential with no recognizable shape under a name that says nothing is not detected
- Boot, seed, deploy and root files must resolve under `Rails.root`; a symlink that leaves it is not read

---

Configuration source discovery (`configuration`, `config_file`, `route_file`, and Ruby under
`lib/**/generators/`) excludes Git-ignored and untracked files, rooted at the
application directory. Incremental dispatch and reload classification apply the
same filter. `skipped_files.json` lists exclusions as `git_ignored` or `untracked`.
When Git cannot run or the application has no `.git`, discovery includes all
otherwise eligible files and the manifest records `metadata.git_filter: "unavailable"`.

### ConfigFileExtractor

**What it captures:** YAML configuration and application data files. Each file under `config.config_file_paths` becomes one `config_file` unit identified by its root-relative path (`"config/settings.yml"`).

**Key details:**
- Default globs: `config/*.yml`, `config/**/*.yml`, `app/data/**/*.yml`. `config/locales/` stays with `I18nExtractor`. Only `.yml` and `.yaml` files are read
- **The file's text is never published.** `source_code` is an outline of key paths, so comments and values cannot reach the index
- `metadata` holds `top_level_keys`, `environments` (top-level keys among `development`, `test`, `staging`, `production`), `environment_keys` (the keys of each environment section, merge keys resolved), `key_paths` (dotted, `[]` for a sequence of mappings), `root_type`, `entry_count`, `erb`, `env_vars` (the names ERB reads from `ENV`), `documents`, `loc`, `values_stored`, `parse_error`, `oversized` and `key_paths_truncated`
- **Secret-bearing files are never opened**, whatever the globs say: a basename containing `credential`, `secret`, `password`, `passwd`, `token`, `private_key`, `api_key`, `apikey` or `keystore`, a `.enc` or `.key` file, and anything under `config/credentials/`. The check also runs on the path a symlink resolves to, and a file that resolves outside `Rails.root` is refused
- `config.config_file_values = true` stores leaf values in `source_code` (`payments.api_host = ledger.example`).
  A value under a credential-named key, a credential-shaped value (the credential scanner patterns, URL userinfo, a long
  mixed letter-and-digit run) and ERB source are still replaced by a marker
- A key that is itself shaped like a credential, or that reads as a generated token, is redacted in either mode, so a mapping keyed by secrets lists `[REDACTED]` in `key_paths`
- ERB is never evaluated: output tags become a placeholder and other tags are dropped before parsing. YAML is read as a syntax tree, so no object is built from file content. Aliases and merge keys are followed under a visit budget and a 2,000-path budget
- A file that does not parse still yields a unit, with `parse_error: true` and its top-level keys from a line scan. A file over 1 MB yields a unit with `oversized: true` and is not read
- **`reads_config` edges.** A unit whose source reads a configuration file links to it with `{ type: :config_file, target: "<path>", via: :reads_config }`, so `dependents` on a `config_file` unit lists its readers. Three reads are recognized: `config_for(:name)` (`config/<name>.yml`), `YAML.load_file` / `safe_load_file` / `unsafe_load_file` (also on `Psych`) with a literal path, a `Rails.root.join` of literals, or a literal prefixed by `#{Rails.root}/`, and a read through a constant listed in `config.settings_readers`. The target comes from the reader's own source and configuration: no file is opened, and a path that is not an indexable configuration file yields no edge
- Per-file in incremental runs. `config/settings*.yml`, `config/database.yml` and the service YAML Rails reads at boot are restart-sensitive, so an incremental run that names one asks for a full extraction in a fresh process

**Example output (abbreviated):**

```json
{
  "type": "config_file",
  "identifier": "config/settings.yml",
  "source_code": "# Config file: config/settings.yml (key paths only, values omitted)\n# Environments: production\nproduction\nproduction.payments\nproduction.payments.api_host",
  "metadata": {
    "top_level_keys": ["default", "production"],
    "environments": ["production"],
    "environment_keys": { "production": ["payments"] },
    "erb": true,
    "env_vars": ["LEDGER_HOST"],
    "values_stored": false
  }
}
```

---

### RouteExtractor

**What it captures:** Every route in the Rails routing table via `Rails.application.routes.routes`. Each route becomes its own `ExtractedUnit`.

**Key details:**
- Pure runtime introspection, reads the live routing table, not `config/routes.rb` AST
- Each unit's identifier is `"VERB /path"` (e.g., `"POST /orders"`). A route that answers every verb (`match '/404', to: 'errors#not_found', via: :all`) is `"ANY /404"` with `metadata.http_method` `"ANY"`, the same convention as mounts and Rack endpoints; its source line reads `match '/404', to: 'errors#not_found', via: :all`
- A route with request constraints is qualified: `"GET /users [subdomain=api]"`, `"GET /users [format=json]"`, `"GET /users [constraint=proc]"` for a callable. Path-segment requirements (`id: /\d+/`) do not qualify
- Routes that still share an identifier are numbered in route order (`"GET /users #2"`) so none are dropped
- Records controller, action, route name, and constraints
- Routes that dispatch to no controller action also become units. They carry `metadata.kind` and the kind is appended to the identifier, so they never collide with (or renumber) a controller route. Controller routes carry no `kind`
  - `mount`: a `mount` (unanchored path). `metadata.app` is the mounted class name (`"Ledger::Engine"`) or the class of a mounted instance. An engine mount links `{ type: :engine, target: "<Engine class>", via: :mount }`, the `EngineExtractor` identifier
  - `redirect`: `to: redirect(...)`. `metadata.redirect_target` is the target path, sorted `key=value` options for an options redirect, or `"dynamic"` for a block. `metadata.redirect_status` holds the status
  - `rack_endpoint`: any other Rack callable (`to: ApiFallback.new`, a lambda). `metadata.app` is its class name
- Kinds are read from the live endpoint behind `route.app` (unwrapping `ActionDispatch::Routing::Mapper::Constraints`), never from the routes file. A blank verb (`mount`, `via: :all`) renders as `ANY`: `"ANY /cable (mount)"`, `"GET /settings (redirect)"`, `"GET / [subdomain=www] (redirect)"`
- These units emit no `route_dispatch` edge. The one route still skipped is a controller route whose action is a dynamic path segment (`get ':action', controller: ...`): it names no single action
- Since routes don't map to individual files, incremental re-extraction re-runs `RouteExtractor` wholesale whenever `config/routes.rb` or a file under `config/routes/` (a `draw` file) changes, it isn't skipped, just not diffed per file
- **Source locations.** Where the runtime exposes `route.source_location` (Rails 7.1+ with `ActionDispatch::Routing::Mapper.route_source_locations` on, the development default), a route drawn in `config/routes.rb` or under `config/routes/` carries that file as its `file_path`, `metadata.line_number`, a `# Source:` line in its source, and a `{ type: :route_file, via: :drawn_in }` edge. A location in a gem, outside the route files, or pointing at a missing file is ignored. Older runtimes, and environments with the flag off, leave `file_path` empty
- **`route_file` units.** `config/routes.rb` and every Ruby file under `config/routes/` is also a `route_file` unit identified by its path, whether or not locations are available. It holds the file's source (redacted like configuration source), `metadata.declarations` (the routing DSL calls the file makes, as `{ line, method, argument }`), `metadata.draws` with a `{ type: :route_file, via: :draw }` edge per `draw`, `metadata.source_locations`, and `metadata.routes` / `route_count` for the routes located in it. Declarations are a static reading of the file, not the routes the runtime expands them into

**Example output (abbreviated):**

```json
{
  "type": "route",
  "identifier": "POST /orders",
  "metadata": {
    "controller": "orders",
    "action": "create",
    "route_name": "orders"
  }
}
```

---

### MiddlewareExtractor

**What it captures:** The full Rack middleware stack as a single ordered unit. Useful for understanding request preprocessing and which middleware is active.

**Key details:**
- Extracts the entire stack as one unit (not one per middleware)
- Records middleware class names, insertion order, and initialization arguments as readable strings
- Argument rendering preserves literal strings and nested array/hash configuration. Procs use source locations; anonymous classes (including Ruby temporary names used by Rails executors/reloaders) use parent names and method source locations. Opaque objects using Ruby's default `to_s` are represented by class, without walking private runtime state. Custom `to_s` output is preserved, so application-defined nondeterministic renderers can still vary. Closure captures and opaque object internals are not serialized.
- No per-file mapping, so incremental re-extraction re-runs `MiddlewareExtractor` wholesale when `config/application.rb`, `Gemfile.lock`, or a file under `config/initializers`/`config/environments` changes

---

## UI component extractors

### PhlexExtractor

**Included in Woods 2.1:** discovery and direct extraction require an existing app-owned source file; dependency components are excluded.

**What it captures:** Phlex component classes (`Phlex::HTML`, `Phlex::SVG` subclasses) from `app/components`. Extracts slots, initialize parameters, sub-component references, frontend module references (see [Frontend references](#frontend-references)), and route helper usage.

**Key details:**
- Phlex components render pure Ruby, no template files to parse separately
- Slots and sub-component composition are extracted from the `view_template` method
- A `render` edge targets the component unit the running app reaches, not the name as written. The source is parsed, and each call is resolved against the loaded constant tables without autoloading:
  - `render TierGrid.new` inside `Billing::V2::ManagePage` follows Ruby constant lookup: the lexical scope of the call site, the ancestors of the class (an included Phlex Kit supplies its components this way), then the top level. `render TierGrid` and `render TierGrid.with_collection(rows)` resolve the same way
  - `Header(title: "x")` is a method call, so the lexical scope does not apply. It resolves through the Kits among the class's ancestors: modules that `extend Phlex::Kit`, or that define a method of that name. `Ui::Header(...)` resolves the named module
  - `menu.NavItem("a")` on a block argument resolves through the class's Kits, then through the Kits of the components the same file renders, when those agree on one answer
  - a lowercase call (`form_with`, `t`, `render partial("x")`) is never a render target, and a capitalized call the runtime shows to be an ordinary method (`Integer("3")`) is ignored
  - an aliased constant (`Card = Ui::Card`) is followed to the component it names
- `metadata.unresolved_renders` lists each capitalized render that names no component class, sorted, as `{ name:, reason: }`. No edge is emitted for it. Reasons: `constant_missing`, `not_a_component`, `no_kit_constant`, `autoload_pending`, `non_module_constant`, `private_constant`, `anonymous_constant`
- `metadata.external_renders` lists each rendered or slotted component class that no application file defines (a gem's component), sorted, as `{ name:, gem: }`. `gem` is the loaded gem that contains the definition, or null. No edge is emitted, because no unit represents the class
- `via: :slot` edges resolve the same way. `renders_one :header, HeaderComponent`, a string class name (looked up from the component class alone, as the framework does), the component a lambda slot builds, and each entry of a `types:` hash target the unit. `metadata.unresolved_slots` lists the rest as `{ name:, reason: }`. When a component both renders and slots the same target, one edge is kept, the `render` one
- `metadata.public_methods` is sorted, and units are emitted in component-name order, so repeated extractions produce identical output

---

### ViewComponentExtractor

**Included in Woods 2.1:** discovery and direct extraction require an existing app-owned source file and runtime ancestry; dependency components are excluded.

**What it captures:** ViewComponent classes from `app/components`. Extracts slots, template paths, preview class references, and collection rendering support.

**Key details:**
- Template path is inferred from the component file name (e.g., `ButtonComponent` → `button_component.html.erb`), next to the component or inside its sidecar directory (`button_component/button_component.html.haml`), for every engine in `Woods::Extractors::TemplateExtensions::DETECTED`
- `metadata.public_methods` is sorted, and units are emitted in component-name order, so repeated extractions produce identical output
- `render` edges and `metadata.unresolved_renders` follow the same rules as [PhlexExtractor](#phlexextractor): `render SummaryComponent.new` inside `Ledger::PageComponent` targets `Ledger::SummaryComponent`. Slot edges, `metadata.unresolved_slots` and `metadata.external_renders` follow them too
- Sidecar templates are read for renders and Kit calls: every ERB and HAML template beside the component file (`button_component.html.erb`) or in its sidecar directory (`button_component/button_component.html.haml`), for the engines registered in `ViewTemplateExtractor::ENGINES`. The edges belong to the component unit. A template is evaluated in the component class, so a constant in it is looked up from that class and its ancestors, not from the modules the class file nests it in: inside `Ledger::PageComponent`'s template, `render SummaryComponent.new` is unresolved and `render Ledger::SummaryComponent.new` is an edge
- **Included in Woods 2.1:** `metadata.sidecar_template` uses an application-relative path, such as `app/components/button_component.html.erb`. Detection still checks the actual file under `Rails.root`; extracting from another checkout does not change this metadata. Re-extract existing component units to update their stored paths.
- Preview class associations are extracted when `<ComponentName>Preview` is found in `spec/components/previews/` or `test/components/previews/`
- A `_path`/`_url` helper that names a live route records an edge to the controller that route dispatches to (`via: :link_to`), as every navigation edge does. A name with no live route records no edge

**Edge cases:**
- Phlex and ViewComponent both scan `app/components`, the orchestrator uses separate extractors for each. A Phlex component won't be extracted by ViewComponentExtractor and vice versa (the filtering is by superclass, not file name)

---

### ViewTemplateExtractor

**What it captures:** ERB, HAML, and jbuilder view templates from `app/views`. Extracts render calls (partials and components), instance variable references, and helper method usage.

**Key details:**
- File-based scanning, no Rails boot needed for the actual file reading
- Records which partials a template renders and which instance variables it expects
- Loads the runtime route collection before caching named helpers, including Rails lazy route sets. Fresh-process incremental view extraction resolves the same navigation targets as full extraction.
- Extracts navigation dependencies: `link_to` and `form_with`/`form_for` calls using `_path`/`_url` route helpers are resolved to controller targets via `RouteHelperResolver`
- Navigation edges use `:link_to` and `:form_action` via types in the dependency array
- Gated by `extract_navigation_edges` config (default: true)
- A rendered partial resolves to the file that exists under any registered engine, so an ERB layout rendering a HAML partial gets an edge to the `.html.haml` unit. The renderer's format wins when several exist. A path-qualified partial (`render 'shipments/row'`) with no file on disk keeps an edge to the engine's own extension.
- A relative partial (`render 'show'`) missing from the template's own directory is looked up through the runtime controller's `_prefixes` (its parents' view paths, then `application/`), as Rails does. A template in a directory no controller or mailer owns (`shared/`, `layouts/`) is rendered through its callers' prefixes: `shared/_navigation` rendering `"account_head"` finds `widgets/_account_head` on a widgets page. Its callers are the owners of the view directories that reach it through render edges, and the owners whose layout it is (or whose layout renders it with `render template: "layouts/<name>"`) (the layout a class names, or the first `layouts/<prefix>` that exists along its prefixes). Each caller resolves the name through its own prefixes, in order. When they agree on one file, the `render` edge targets it. A template nothing reaches falls back to `application/`.
- `render template: "dir/name"` records a `render` edge to the template file it names, so a layout that renders another layout passes its callers on. A bare template name, or a path no file holds, records no edge.
- A relative partial that no caller resolves, or that callers resolve to different files, records no edge. It is listed in `metadata[:unresolved_partials]` as `{ kind: "caller_prefix", name:, candidates: }`, with every file a caller resolved it to.
- A render or route helper inside a template comment produces no edge and no `partials_rendered` entry: ERB `<%# ... %>` and `<% # ... %>`, HAML `-#` blocks and `- # ...` lines, Ruby comments in jbuilder.
- The `view_render` edge exists only when the controller the directory names is a runtime `ActionController::Base` or `ActionController::API` subclass. Mailer view directories link to their `ActionMailer::Base` subclass with a `:mailer` edge.
- Partials whose path is only known at runtime are listed in `metadata[:unresolved_partials]` and never become edges: an interpolated name in any engine (`render "rows/#{kind}"`, kind `interpolation`), and in jbuilder a helper-built path (`json.partial! some_path_helper(...)`, kind `helper`) or an object (`json.partial! @order.customer`, kind `object`). Each entry is `{ kind:, name: }`.
- **Helper call edges** (see [Application helper calls](#application-helper-calls)): a template calling `pretty_date(x)` gets a `:helper_call` edge to the helper module that defines `pretty_date`, and a `:helper_method` edge to the controller that declares a name with `helper_method`. `metadata[:helper_calls]` lists the called names per module.
- Frontend module references (`x-data`, `data-controller`, custom element tags) become `js_module` edges; see [Frontend references](#frontend-references)
- **Partial locals (ERB, woods#798).** `metadata[:partial_renders]` lists each literal partial render in the template as `{ partial:, target:, locals:, implicit_local:, dynamic_locals:, line: }`. `target` is the render edge's target, or nil when caller prefixes disagree. `implicit_local` is the local an `object:` or `collection:` render defines. On partials, `metadata[:locals_read]` lists the bare identifiers and literal `local_assigns` keys the template reads. It is lexical and wide, because a helper call reads like a local, so a passed local missing from it is unread, never the reverse. `locals_read_dynamic` is set when a key is computed or `binding` is used. `locals_declared` (`{ required:, optional:, any: }`) is set when a strict-locals magic comment exists. All of these are read with Prism from the tags' Ruby, kept on its own lines. Haml and jbuilder publish none of these keys (an engine opts in through `scan_partial_locals`).

**Template engine coverage.** ERB, HAML, and jbuilder are parsed. All three engines regex-scan the template source; no HAML gem is loaded at extraction time. HAML scans follow comma-continued multi-line Ruby and skip `-#` comment bodies. In filter bodies other than `:ruby` and `:erb` they skip the literal text but read each `#{...}` interpolation, which HAML evaluates. Slim and Turbo Streams are not parsed; an app using Slim as its primary view engine gets zero view-layer coverage from this extractor. Frontend module references are read from every parsed engine; see [Frontend references](#frontend-references). The MCP `structure` tool surfaces the supported engine list via the `template_engines` field. The pluggable `Woods::Extractors::ViewEngines::Base` protocol and the `ViewTemplateExtractor::ENGINES` registry shipped with issue #110, Slim / Turbo implementations become plug-in additions: subclass `Base`, implement `name` / `extensions` / the three `scan_*` methods / `resolve_partial_identifier` / `scan_navigation_candidates` (and optionally `scan_unresolved_partials`, `scan_method_calls` and `scan_partial_locals`), and append the class to `ENGINES`.

#### Application helper calls

Rails mixes every module under `app/helpers` into every view, so a template
calls `pretty_date(x)` without ever naming `DateHelper`. Constant references
cannot see that, and a helper module unit had no incoming edge. Two
supporting utilities close the gap for view templates, Phlex components, view
components, mailers and controllers.

`HelperCatalog` (`lib/woods/extractors/helper_catalog.rb`) is the application's
helper method catalog, built once per extractor instance:

| Source | What it contributes |
|---|---|
| Prism over `app/helpers/**/*.rb` | The public instance methods each module body defines (name, module, file, line). `private`, `protected`, `private :name` and `private def` are honored; `self.` methods and nested classes are not helpers. |
| Runtime `_helpers` ancestry of every app controller and mailer | App modules mixed in with `helper Formatting` from outside `app/helpers`, read from the file that declares them. |
| Runtime `public_instance_methods(false)` of each catalog module | Methods defined dynamically (`define_method`, `alias_method`) in one of the module's own files. |
| Runtime `_helpers.instance_methods(false)` of each controller or mailer that owns its own helpers module | Names declared with `helper_method` or in a `helper do` block, attributed to the declaring class. A class sharing its superclass's module declares nothing, so Rails' own `helper_method` names never attach to `ApplicationController`. |

`HelperCallScan` (`lib/woods/extractors/helper_call_scan.rb`) finds the calls.
One `StringScanner` token pass per source against the catalog's name set, so
the cost is linear in the source whatever the catalog size. Each engine hands
over only its Ruby: ERB tag bodies (with `<%# locals: (...) %>` strict locals),
HAML script lines, attribute lists, interpolations and `:ruby`/`:erb` filter
bodies, the whole of a jbuilder template. Markup and plain text are never
read, so a word of copy that matches a helper name is not a call. A name is
also not a call when it is a symbol, a hash label, a method on another
receiver, a definition, string or heredoc text, a comment, or a local (an
assignment target, a block parameter, a `local_assigns`/`defined?` probe).

Resolution is per calling context:

- A template resolves through its owning controller or mailer (the class the
  view directory names). A layout, a shared partial and a component resolve
  through `ApplicationController`.
- When the context's `_helpers` module knows the name, the edge goes to the
  definition Rails would run (`instance_method(name).owner`). Otherwise every
  module defining the name is a target; more than one target is recorded in
  `metadata[:ambiguous_helper_calls]` (`name => [modules]`).
- A receiverless call inside a class (component, mailer, controller) resolves
  only when the class includes the catalog module that defines the name and
  does not define it itself. A `helpers.x` call, `use_helpers :x` or
  `delegate :x, to: :helpers` resolves through the class's own helpers.
- Only names in the catalog match. Rails built-ins (`link_to`, `t`, `render`)
  and partial locals produce no edge.

Output on the calling unit:

| Field | Shape |
|---|---|
| dependency `{ type: :poro \| :lib \| :concern, target: 'DateHelper', via: :helper_call }` | One per helper module called; the type is the unit type the module's file is indexed as |
| dependency `{ type: :controller \| :mailer, target: 'WidgetsController', via: :helper_method }` | One per declaring class whose `helper_method` name is called |
| `metadata[:helper_calls]` | `{ 'DateHelper' => ['pretty_date', 'short_date'] }`, module-sorted, names sorted |
| `metadata[:helper_method_calls]` | `{ 'WidgetsController' => ['current_widget'] }` |
| `metadata[:ambiguous_helper_calls]` | `{ 'label_for' => ['LedgersHelper', 'WidgetsHelper'] }` |
| `metadata[:helper_methods]` (controllers and mailers) | Names the class itself declares with `helper_method` |

Each key is present only when non-empty, so a unit with no helper calls is
byte-identical to its pre-2.2 form. Incremental maintenance re-runs the five
consumers wholesale when a helper source changes; see
[Incremental extraction](INCREMENTAL_EXTRACTION.md#wholesale-re-runs).

---

### JsModuleExtractor

**What it captures:** one shallow `js_module` unit per JavaScript or TypeScript file under `config.javascript_paths` (default `app/javascript/**/*.{js,ts,jsx,tsx,mjs}` and `app/assets/javascripts/**/*.js`; see [JavaScript paths](CONFIGURATION_REFERENCE.md#javascript-paths)). The identifier is the root-relative path.

**Key details:**
- Shallow by design. No JavaScript toolchain and no AST: a linear `StringScanner` token pass (`Woods::Extractors::JsTokenizer`) skips comments, strings, template literals and regular-expression literals, and `JsModuleFacts` reads the rest. Dynamic registration (a name built at runtime, a loop over a manifest) is not seen.
- `metadata.kind` is one of `stimulus_controller`, `alpine_data`, `stencil_component`, `custom_element`, `module`. `language` is `javascript` or `typescript`.
- `metadata.default_export` (name or `null`), `has_default_export`, `named_exports` (sorted), and `imports`: one entry per specifier with `names`, `kind` (`static`, `dynamic`, `require`, `reexport`) and `resolved`, the module path when the specifier names a local file (relative, `@/` and `~/` aliases, bare paths under a configured root, index files, extension swaps). A package import resolves to `null`.
- `metadata.registered_names` lists the names other code uses for this module, each `{ kind:, name:, source: }`, with `source` one of `registration`, `filename`, `global`, `stencil`, `define`. `metadata.registers` lists names this file registers for another module. `metadata.stimulus_loaders` records `eagerLoadControllersFrom` / `lazyLoadControllersFrom` calls.
- Runs indexing JavaScript modules read the module tree on first use and share it across frontend extractors.
  The source stored for a module comes from the same read as its registration metadata.
  A later run picks up edits made after discovery.
  If a captured module disappears before the final check, extraction stops so you can retry the complete batch.
- **Name resolution** (`Woods::Extractors::JsModuleRegistry`), per run. Stimulus: `application.register("clipboard", ClipboardController)` beats the `controllers/**/*_controller.{js,ts}` filename convention (`controllers/ledgers/line_item_controller.js` registers `ledgers--line-item`; loader directories count as `controllers/` too). Alpine: `Alpine.data("dropdown", ...)` beats `window.dropdown = function`. Custom elements: Stencil `@Component({ tag: "x-card" })` and `customElements.define("x-card", Card)`. `Alpine.store` names are recorded but no template edge targets them. A registration whose value is imported lands on the defining module, following barrel re-exports; an inline value lands on the registering module. Two modules claiming one name at the same precedence resolve to nothing.
- Edges: `via: :import` to each resolved local import. Package imports produce no edge.
- **Size cap:** a file over 200 KB (`JsModuleExtractor::MAX_SOURCE_BYTES`) keeps its metadata but stores an empty `source_code`, with `metadata.source_omitted: true`; `source_bytes` is always recorded. A file over 2 MB is listed but not tokenized (`analysis_omitted: true`).
- Excluded wherever a glob reaches them: `node_modules/`, `vendor/`, `public/`, `dist/`, `build/`, `builds/`, `tmp/`, `coverage/` directories, `*.min.js`, `*.d.ts`.
- JavaScript tests (`*.test.*`, `*.spec.*`, `__tests__/`, `__mocks__/`, `spec/` and `test/` directories) are skipped unless a configured glob names them; see [JavaScript paths](CONFIGURATION_REFERENCE.md#javascript-paths).
- Incremental re-extraction re-runs `JsModuleExtractor` wholesale on any module change: a module's registered names come from whichever file registers them. When that re-run moves the name-to-module map, the components, view components and view templates are re-run too (`Extractor::JS_NAME_CONSUMER_EXTRACTORS`); a body edit that moves no name re-runs none of them. `woods:refresh[js_modules]` cascades the same way. Changing `javascript_paths` itself needs one full extraction; incremental runs refuse until then (`Woods::ExtractionConfigChanged`).

### Frontend references

`PhlexExtractor`, `ViewComponentExtractor` and `ViewTemplateExtractor` scan their source for the names server-rendered markup uses to reach JavaScript (`Woods::Extractors::FrontendReferences`):

| Reference | Forms read | Edge |
|---|---|---|
| Alpine data | `x-data="dropdown"`, `x-data="picker({ ... })"`, `"x-data": "..."`, `x_data: "..."`, `"x-data" => "..."` | `{ type: :js_module, via: :alpine_data }` |
| Stimulus controller | `data-controller="a b"` (one edge per name), `data_controller: "..."`, `data: { controller: "..." }` | `{ type: :js_module, via: :stimulus_controller }` |
| Custom element | `<x-shipment-card>`, HAML `%x-shipment-card`, Phlex `register_element :x_shipment_card` | `{ type: :js_module, via: :custom_element }` |

Woods checks each whitespace-separated Stimulus name independently.
For `data-controller="admin<%= suffix %> clipboard"`, only `clipboard` is a literal name.
Woods skips the dynamic name even if a module registers its `admin` prefix.
The scanner recognizes ERB tags and ordinary Ruby interpolation within quoted attributes.
It does not evaluate expressions or parse arbitrary Ruby syntax such as percent literals inside interpolation.

A ViewComponent's sidecar template (`metadata.sidecar_template`) is scanned with its Ruby source. Comments never produce a reference: ERB comment tags, HAML `-#` comments and Ruby comments are blanked first. A component's heredoc markup (`erb_template <<~ERB`) is still read. An anonymous scope (`x-data`, `x-data="true"`, Phlex `"x-data": true`, or any other JavaScript literal or keyword), an inline object (`x-data="{ open: false }"`), a `$store` reference, an interpolated value, and a routing `controller:` option outside a `data:` hash produce nothing. A name no module registers produces no edge and is listed in `metadata[:unresolved_frontend_references]` as `{ kind:, name: }`; `turbo-frame` and other framework elements land there unless the app defines them. The earlier dangling `:stimulus_controller` edges (`via: :html_attribute`) are gone: a Stimulus reference is now either a `js_module` edge or an unresolved entry.

#### Stimulus action descriptors

A template or component with literal [Stimulus actions](https://stimulus.hotwired.dev/reference/actions)
can also carry `metadata.stimulus_actions`.
For example, a button with `data-action="click->clipboard#copy"` can produce this entry.

```json
{
  "descriptor": "click->clipboard#copy",
  "controller": "clipboard",
  "method": "copy",
  "module": "app/javascript/controllers/clipboard_controller.ts"
}
```

Woods scans quoted `data-action` values and literal Ruby equivalents such as
`data: { action: "clipboard#copy" }` and `data_action: "clipboard#copy"`.
Within a `data:` hash, only a direct `action:` key counts. An `action:` option inside
a nested `url_for(...)` call and markup examples inside quoted tooltips are ignored.
Woods skips tokens containing interpolation and sorts unique entries by descriptor.
Shorthand actions retain their original text without an inferred event name.

To investigate a click, find the template and follow the module path to inspect the named method.
A null module means Woods could not resolve a unique registration.
The descriptor records what the markup says.
It cannot establish that the controller is in scope, that the method exists or that the event fired.
A descriptor alone creates no dependency edge.
The field is absent when no supported literal descriptor was found.
Older indexes may also omit it.

---

### DecoratorExtractor

**What it captures:** Decorator, presenter, and form object classes from `app/decorators`, `app/presenters`, and `app/form_objects`.

**Key details:**
- These directories are also added to `EXTRACTION_DIRECTORIES` for eager loading
- Extracts delegated methods, wrapped model class, and custom presentation methods

---

## Data layer extractors

### ConcernExtractor

**What it captures:** `ActiveSupport::Concern` modules and the other mixins of the concerns directories.

**Which modules are concerns (#996).** A module is a `concern` unit when either holds:

| Rule | Check | Example |
|---|---|---|
| Directory | Its file is under an `app/**/concerns` directory (`app/models/concerns`, `app/controllers/concerns`, nested ones such as `app/models/gateway/stripe/concerns`) and declares a module with mixin content in code: `extend ActiveSupport::Concern`, an `included do` or `class_methods do` block, or a method | `app/models/concerns/sluggable.rb`, a plain mixin |
| Runtime | The loaded module extends `ActiveSupport::Concern`: `mod.singleton_class.include?(ActiveSupport::Concern)`, wherever the module lives under `app/` or `lib/` (and `config.unclaimed_ruby_paths`), whether or not anything includes it | `app/models/billing/chargeable.rb` with `extend ::ActiveSupport::Concern` |

A module a live model mixes in also stays a concern, as before. The runtime
check resolves each module a file declares through its constant name, without
autoloading; it never walks the object heap and never reads source to decide,
so a comment or string that mentions `ActiveSupport::Concern` is not evidence.
One classification is computed per run and shared by the concern, PORO and
library extractors and by incremental reconciliation, so a module is published
under one type only: a promoted module is not also a `poro` or `lib` unit.

**Limit:** a module that is never loaded (a `lib/` file outside the autoload
paths, or any module during an incomplete eager load) has no runtime answer. It
keeps the type its other rules give it (`lib`, for example). That is not a
claim about what the module is.

`metadata.concern_type` and `uses_active_support` follow the runtime answer
for a loaded module; for an unloaded one they come from its code (comments
excluded). They never decide the unit type.

**Key details:**
- Scans: every `app/**/concerns` directory (the directory rule), and for the runtime rule each module declared in `app/` and `lib/` Ruby
- Extracts included hooks, `ClassMethods` block, instance methods, and class methods added by the concern
- `include` and `extend` edges and `metadata.included_modules` come from real calls with constant arguments,
  read from the Prism tree: `include A, B`, `include(A)`, `include ::A::B`, `self.extend A` and a multi-line
  argument list.
  A comment, string, heredoc or method name that contains the word declares nothing, and neither does `extend self`.
  Calls on another receiver and calls inside a method count too, so a hook's `base.include A`,
  `base.class_eval { include A }` and an `included do` block's `include A` all list `A` and give its edge.
  `metadata.included_modules` leaves out a module the concern declares in its own body, however the call names it
  (`ClassMethods`, `self::ClassMethods`, `Trackable::ClassMethods` inside `Trackable`), resolved by lexical lookup
  over the modules the file declares.
  `self::X` names the enclosing module's `X` only where Ruby evaluates `self` as that module: in its body and in its
  `def self.` methods.
  Inside a block (`included do`, `base.class_eval { }`) or an instance method it names nothing: no edge, no listing.
  The `*Helper` includes of Phlex, ViewComponent and mailer units count only calls without a receiver or on
  `self`, outside a method body.
- For promoted runtime modules, metadata and dependencies use only that module’s declarations, excluding sibling and nested helper owners. Full redacted file source remains available as context.
- Class-method names include both `class_methods do` and the conventional `module ClassMethods` form.
- Dependencies on models and other concerns are tracked
- Note: concerns are *also* inlined into model/controller source by ModelExtractor and ControllerExtractor. ConcernExtractor produces standalone units for direct lookup

---

### PoroExtractor

**What it captures:** Plain Ruby objects in `app/models` that are not ActiveRecord (non-AR classes, excluding concerns). Woods 2.1 writers also discover callable standalone modules as described below.

It also sweeps Ruby under `app/` that no file-based extractor owns: helpers,
view models, routing constraints, an app-local `app/lib`, and non-component
Ruby beside components. The sweep follows `config.unclaimed_ruby_paths`; see
[Unclaimed Ruby paths](CONFIGURATION_REFERENCE.md#unclaimed-ruby-paths). Swept
units carry `metadata.discovered_via: "unclaimed_sweep"`. Classes owned by a
class-discovered extractor (controllers, mailers, channels, components, jobs,
serializers, GraphQL) are never emitted by the sweep.

A file under the globs that another extractor owns, but for which that
extractor emits nothing (helpers beside a serializer base, a module in a
services directory, a batch loader under `app/graphql`), falls back to the same
PORO path. Those units carry `metadata.discovered_via: "owner_fallback"`. The
decision is made per file after every typed extractor has run, in full and
incremental extraction alike. When a class later joins or leaves a
class-discovered family through another file (a parent gains
`include Sidekiq::Job`), incremental extraction drops or restores its PORO unit
to match a full run.

A file a GraphQL extractor owns also contributes its nested classes through the
same fallback, never its primary class: `Types::CartType::DiscountWithCart`, a
nested `Error < StandardError`, or a `Line = Struct.new(...)` inside a type file
becomes a `poro` unit at that path. A nested class is a unit when it has a method
of its own, is a `Struct.new` / `Data.define` subclass, or has an `Error` /
`Exception` superclass; a bare class is a namespace. The same rule applies to
classes nested in a namespace file. Incremental extraction redoes a type file's
nested units when its GraphQL unit is written, and prunes them with the file.

A file with no class or module body can still own top-level constants
(`EmailPattern = /.../`, `Gateway::Billing::Countries = %w[...]`). Each assignment
whose runtime `const_source_location` is that file, and whose value is not a
module, becomes a `poro` unit with `metadata.ruby_kind: "constant"` and
`metadata.value_kind` read from the syntax: `regexp`, `array`, `hash`, `string`,
`symbol`, `number`, `range`, `boolean`, `nil`, or `expression`. A trailing
`.freeze` does not change the kind.

**Key details:**
- Scans `app/models` for files that don't define an `ActiveRecord::Base` descendant
- Common examples: value objects, form objects placed in `app/models`, domain structs
- Excludes concerns (those go to ConcernExtractor)
- `parent_class` and the generated Parent annotation describe the selected unit declaration only. Nested or sibling classes cannot supply its parent. An implicit `Object` parent, a dynamic superclass expression, or unparseable source produces `nil`; explicit constant-path parents retain their source names.

#### Assigned value classes

**Included in Woods 2.1.** Direct assignments such as
`Criteria = Struct.new(:value)` and `Page = Data.define(:items)` can own a PORO
unit inside class or module namespace wrappers. Discovery uses the active
loader's expected constant where available, then verifies the loaded class,
core factory, ancestry and canonical assignment file. For example, a reopened
`Products::Search` containing `Criteria = Struct.new(...)` in its child file
produces `Products::Search::Criteria`, not another `Products::Search` unit.

The same verified naming applies to [library files](#libextractor). Shadowed
factories, aliases, arbitrary `Class.new` assignments and unloaded nested value
classes are not promoted by this check. Existing top-level named-Struct lookup
identities remain compatible, but an alias is not a verified reference target.
A callable canonical module sharing the file retains its own PORO unit. Library
extraction preserves its canonical primary module when it matches the file's
identity or has its own methods defined there; namespace-only child-file wrappers
do not displace the assigned child. An assigned class can be the target of a
`code_reference` edge, but references inside its Struct/Data constructor block
remain unsupported because the block does not establish ordinary lexical class
nesting. Woods does not execute the constructor or its method bodies.

Run a **full extraction** after upgrading the writer. It repairs older wrapper
identities and rebuilds the source-reference cache in format 3; incremental
extraction refuses format 1 even when source files are unchanged. Existing
readers can continue serving the last published index until the full extraction
succeeds. Genuine collisions between different files still refuse publication.

**Standalone modules — included in Woods 2.1.** A named,
loaded module whose canonical declaration and own methods are defined under
`app/models` can produce a `poro` unit with `metadata.ruby_kind: "module"` and
`parent_class: null`. This includes `def self.method`, `module_function`,
`class << self` methods and plain instance-method mixins. Discovery uses runtime
ownership and source locations without calling those methods.

Two more module shapes produce a unit:

| Shape | Evidence | Metadata |
|---|---|---|
| A method wrapped by a helper from another file | A prepended wrapper (a memoizer) is skipped through the super chain; a method redefined in place still counts when this module body declares it with `def` | Same as any module |
| A constant-only module | Non-module constants declared inside the module body | `constants: [...]` |

When a namespace file's governed constant is a module, classes nested in it are
units too, if each defines at least one method and is canonically declared in
that file. A bodiless helper such as `class Error < StandardError; end` stays
inside its owner's source.

Namespace-only wrappers (no methods, no constants), aliases, unloaded
constants, gem-owned modules and methods supplied only by another file do not
establish standalone ownership.
An app module included by a live model, or one that extends
`ActiveSupport::Concern`, belongs to `ConcernExtractor` and is never a `poro`
unit as well (see [ConcernExtractor](#concernextractor)); an earlier writer
published an `ActiveSupport::Concern` no live model includes as a `poro` unit
with `active_support_concern: true`. Any other library module remains owned
by `LibExtractor`. Separate callable modules sharing a
source file retain their own identities. Ordinary class PORO identifiers stay unchanged.

Incremental extraction and model/PORO/concern refreshes reconcile ownership when
an includer changes even if the module's file does not. Incomplete eager loading
cannot prove that a former concern became standalone or that an undiscovered
module disappeared. Those units remain retained unless positive ownership
evidence supersedes them; changed source for a retained unit refuses publication
until a complete run can re-extract it.

Module discovery and reference resolution are separate: a module with
`class << self` methods can be indexed even though references inside that scope
remain unresolved by the [constant-reference pass](#constant-source-references).
Run a full extraction when upgrading to establish the new units and their
reference cache; updating only the reader does not add them.

---

### SerializerExtractor

**What it captures:** Serializer classes for ActiveModelSerializers, Blueprinter, Alba, and Draper. Auto-detects which serialization gems are loaded.

**Key details:**
- Each supported library is probed with `defined?` before attempting extraction
- Extracts serialized attributes, associations, and any custom method overrides

---

### ValidatorExtractor

**What it captures:** Every class a file under `app/validators/` is named for, with its validation rules. `ActiveModel::Validator` and `ActiveModel::EachValidator` subclasses are one shape; a plain validator object (an arg-less `validate`, `valid?`, or delegated `errors`) is another.

**Key details:**
- File-based scanning; extracts `validate`/`validate_each` logic and the attribute being validated
- `metadata[:validator_type]` records the shape: `:each_validator`, `:validator`, or `:plain` when no ActiveModel shape is recognized
- A model that constructs a plain validator gains a `validator` edge to it

---

### ManagerExtractor

**What it captures:** `SimpleDelegator` subclasses that wrap a model. Records the wrapped model class, all public methods, and the delegation chain.

**Included in Woods 2.1:** after eager loading, discovery checks the
selected class's actual delegator ancestry and source ownership. Application
base classes and leading `::` therefore work without changing the unit identity;
an unrelated or foreign same-named class cannot supply that proof. When the class
is unavailable, the extractor retains its limited direct-declaration fallback
without triggering autoloads. `delegation_type` reflects resolved SimpleDelegator
ancestry; unknown delegation mechanisms remain `unknown`.

---

## API & authorization extractors

### GraphQLExtractor

**What it captures:** graphql-ruby schemas, types, mutations, queries, and resolvers. Produces four distinct unit types from one extractor.

**Included in Woods 2.1:** install 2.1.0 or later for the discovery fixes below. For Git/path installs, verify the exact revision and loaded gem path; the declared development version alone does not establish availability.

**Key details:**
- Scans every current, named application `GraphQL::Schema` subclass and unions their runtime type inventories by canonical Ruby constant name. Distinct Ruby classes can share a schema-local GraphQL name. A type used as the query root of any schema has one `graphql_query` identity.
- Produces unit types: `graphql_type`, `graphql_mutation`, `graphql_resolver`, `graphql_query`. Schema classes use `graphql_type` with `metadata.graphql_kind: "schema"`; their source includes configuration such as `max_complexity` for lookup and source search.
- Scans governed declarations in `app/graphql`, including unattached resolvers. Loaded declarations qualify through GraphQL ancestry, so application superclass chains, leading `::`, and superclass whitespace do not affect discovery. Reflection reads schema/type metadata without executing field or resolver bodies.
- File discovery also retains ordinary Ruby subclasses of the loaded `Resolvers::Base` class, including application inheritance chains. These helpers keep their historical `graphql_type` identity even when mutations call them with `new(...).call` rather than registering them as graphql-ruby resolvers. Woods verifies actual ancestry; placing an unrelated class in a `resolvers/` directory does not qualify it.
- When graphql-ruby or a declaration is unavailable, file discovery retains its limited recognized-source-form fallback; it cannot establish arbitrary application superclass ancestry. Woods does not trigger pending declaration autoloads itself.
- Extracts field metadata (types, descriptions, complexity, arguments), authorization patterns (Pundit, CanCan, `authorized?`), and dependencies on models/services
- Dependency targets are whole constant paths, read as written and resolved lexically against loaded constants (innermost nesting outward, then the top level). A path nothing loaded answers to is kept as written, never shortened to one segment. graphql-ruby's own `GraphQL::` constants, core and gem classes other than ActiveRecord models, value constants, and comments produce no edge. `resolver:` and `mutation:` field options emit a `field_resolver` edge to the wired class.
- Incremental extraction handles changed files and runtime inventory additions, and reclassifies an unchanged type when its query-root role changes. Runtime inventory absence alone does not delete units: unattached file-defined resolvers remain valid, and runtime-only removals still require a full extraction or `woods:refresh[graphql]` after the application reloads.
- A failed schema inventory logs the schema name and stops full, incremental, or refresh publication; the prior generation remains active. Fix the introspection error and retry the complete extraction batch.
- If application eager loading is incomplete, incremental extraction and refresh refuse a change to an existing GraphQL unit's kind rather than demoting a query root whose schema might not have loaded. Retry after a complete application boot.
- Runtime source locations take precedence over convention-named files. Initializer-built `Class.new` schemas/types can be indexed, but this does not add method-body `code_reference` ownership for generated declarations; see [source-reference coverage](#constant-source-references).
- `parent_class` and summary chunks describe the selected declaration's explicit constant-path superclass, preserving its written qualification. Nested or sibling declarations and literal text cannot supply a parent. Implicit Object, module interfaces, dynamic superclass expressions, unavailable source, and invalid source have no declared parent (`null` metadata; `unknown` in summaries). This is source declaration metadata, not resolved runtime ancestry.

**Example output (abbreviated):**

```json
{
  "type": "graphql_type",
  "identifier": "Types::UserType",
  "metadata": {
    "fields": [
      { "name": "id", "type": "ID!", "description": null },
      { "name": "email", "type": "String!" }
    ],
    "authorized_by": "pundit"
  }
}
```

---

### GraphQLOperationExtractor

**What it captures:** client-side GraphQL operation documents: the queries, mutations, subscriptions and fragments the application's own clients send. One `graphql_operation` unit per named operation and per fragment.

**Key details:**
- Scans `.graphql` / `.gql` files matching `config.graphql_document_paths` (default `app/javascript/**/*.{graphql,gql}` and `app/frontend/**/*.{graphql,gql}`; see [GraphQL document paths](CONFIGURATION_REFERENCE.md#graphql-document-paths)). Paths under `node_modules` never match.
- Parses with graphql-ruby's own parser. The gem is optional: when it is not loaded the family is skipped and one `info` line says so. A document that does not parse, or that holds schema definitions (an SDL dump such as `schema.graphql`), is skipped, logged, and listed in `skipped_files.json` with reason `parse_error` or `schema_definitions`; with the gem absent every document is listed as `graphql_unavailable` (see [Index layout](INDEX_LAYOUT.md)).
- Identifier: `gql:<OperationName>`. An anonymous operation is `gql:<document path>`. A later definition of a name another document already uses is `gql:<Name>@<document path>` (documents are read in path order).
- Selections resolve against the booted schema by reading field metadata only; no field, resolver or `resolve_type` body runs. With several schemas, each definition uses the schema that leaves the fewest selections unresolved (ties go to the first by name), recorded in `metadata.schema`.
- Edges (`via`):
  - `root_field`: each top-level field to the unit it resolves through, the resolver or mutation class, else the type that defines the field.
  - `type_reference`: every object, interface or union type the definition selects on.
  - `fragment_spread`: the fragment unit a spread names. The fragment in the same document wins; otherwise every fragment of that name is linked.
- An edge is emitted only when `GraphQLExtractor` publishes a unit for the target. Schema drift is metadata, never a dangling edge: `unknown_fields` (`Type.field`), `unknown_types` (type conditions) and `unknown_fragments` (spreads with no definition).
- Metadata: `kind` (`query`, `mutation`, `subscription`, `fragment`), `operation_name`, `document_path`, `line`, `variables` (name, type, printed default), `type_condition`, `top_level_fields`, `field_selections`, `fragment_spreads`, `schema`.
- No single-file extraction method. Incremental extraction re-runs the extractor wholesale on any document change under the configured roots and on any `.rb` change under `app/graphql`. A schema defined outside `app/graphql` needs a full extraction to refresh the documents that select it.

**Example:**
```json
{
  "type": "graphql_operation",
  "identifier": "gql:WidgetList",
  "file_path": "app/javascript/widgets/widget_list.graphql",
  "metadata": {
    "kind": "query",
    "operation_name": "WidgetList",
    "line": 1,
    "variables": [{ "name": "first", "type": "Int", "default": "10" }],
    "top_level_fields": ["widgets"],
    "field_selections": ["Query.widgets", "Widget.id"],
    "fragment_spreads": ["WidgetFields"],
    "schema": "LedgerSchema",
    "unknown_fields": ["Widget.legacyCode"]
  },
  "dependencies": [
    { "type": "graphql_resolver", "target": "Resolvers::WidgetsResolver", "via": "root_field" },
    { "type": "graphql_type", "target": "Types::WidgetType", "via": "type_reference" },
    { "type": "graphql_operation", "target": "gql:WidgetFields", "via": "fragment_spread" }
  ]
}
```

### PunditExtractor

**What it captures:** Pundit policy classes with their action methods (`index?`, `show?`, `create?`, `update?`, `destroy?`, and custom predicates).

**Key details:**
- Pairs policy units with their corresponding model (e.g., `UserPolicy` → `User`)
- Extracts scope class and `resolve` method when present

**Included in Woods 2.1:** a loaded policy's actual ApplicationPolicy
ancestry, including namespaced and intermediate application bases, establishes
Pundit inheritance. The selected constant must belong to the source being read;
aliases and foreign same-named classes do not qualify. Without a loaded class,
direct ApplicationPolicy declarations and the existing user/record conventions
remain supported. Woods does not invoke pending autoloads to classify a policy.
The generic PolicyExtractor retains its existing policy units and applies the
same ancestry correction to `metadata.is_pundit`.

---

### PolicyExtractor

**What it captures:** Policy classes with decision methods and eligibility rules, including plain Ruby objects used for authorization decisions.

**Key details:**
- Scans `app/policies`; `metadata.is_pundit` identifies recognized Pundit-style classes
- Extracts public predicate methods and their dependencies

---

## Infrastructure extractors

### EngineExtractor

**What it captures:** Mounted Rails engines via runtime introspection. Records mount points and route counts for each engine.

**Key details:**
- Uses `Rails::Engine.subclasses` at runtime, finds both gem-mounted and in-repo engines
- Engine units don't map to individual files, so incremental re-extraction re-runs `EngineExtractor` wholesale when `config/routes.rb` or `Gemfile.lock` changes
- A mounted engine may duplicate some routes; the deduplication phase handles this

---

### PackageExtractor

**What it captures:** Packwerk / pks package boundaries from every `package.yml`, one unit per package. No Rails boot is needed for the read itself.

**Key details:**
- Identifier is the package directory relative to `Rails.root` (`.` for the root package), the same name Packwerk uses
- Honors `packwerk.yml` `package_paths` and `exclude`; without one, `**/` with the Packwerk default excludes (`bin`, `node_modules`, `script`, `tmp`, `vendor`)
- With those exact defaults, excluded top-level directories are pruned before discovery descends into them, so an index or snapshots under `tmp/` do not add package-scan work. Custom patterns or exclusions retain their configured glob behavior. Hidden directories and symlink directories are not recursively followed by default.
- `metadata`: `name`, `dependencies` (sorted), `enforce_dependencies` (`true`, `false`, or `"strict"`), `enforce_privacy`, `layer` (pks), `public_path`, `owner`
- Each declared dependency becomes a `{ type: :package, target: <name>, via: :package_dependency }` edge
- Package membership on other units (`metadata[:package]`, below) does not depend on how a unit was discovered: any registered unit with a file path under a package root is annotated. The undeclared cross-package edge report remains a follow-up, not this extractor. Discovery is the separate open gap: a pack-resident file-based unit is not yet found by `PathDispatcher` when only its `package.yml` changes (follow-up B-175), so it carries no membership only because it has no unit at all yet, not because membership skips it
- Woods does not enforce anything. `pks check` and `packwerk check` own enforcement; Woods shows the boundary before an agent writes the cross-package call
- Whole-app: any `package.yml` or `packwerk.yml` change re-runs the extractor wholesale

**Example output (abbreviated):**

```json
{
  "type": "package",
  "identifier": "packs/billing",
  "file_path": "packs/billing/package.yml",
  "metadata": {
    "name": "packs/billing",
    "dependencies": [".", "packs/accounts"],
    "enforce_dependencies": "strict",
    "layer": "product",
    "owner": "billing-team"
  },
  "dependencies": [
    { "type": "package", "target": ".", "via": "package_dependency" },
    { "type": "package", "target": "packs/accounts", "via": "package_dependency" }
  ]
}
```

#### Package membership

Every single-file app-owned unit under a package root carries `metadata[:package]` with the package name (longest root wins; `.` when only a root package exists). Framework sources and units with no path never carry it. The graph node carries the same value as `package`. When a `package.yml` changes, an incremental run re-annotates every unit whose package changed in the same run, so `metadata[:package]` never lags behind the file that defines it.

---

### I18nExtractor

**What it captures:** Locale files from `config/locales` with the full translation key hierarchy.

**Key details:**
- Scans `config/locales/**/*.{yml,yaml}`
- Produces one unit per locale file with the nested key structure flattened in metadata
- Useful for answering "what locales do we support?" and "what keys exist under X?"

---

### ActionCableExtractor

**What it captures:** ActionCable channel classes with stream subscriptions, subscribed/unsubscribed hooks, broadcast patterns, and action methods.

**Key details:**
- Discovers via `ActionCable::Channel::Base.descendants`. **Included in Woods 2.1:** discovery and direct extraction exclude dependency-owned source files.
- Records stream names, authentication checks in `subscribed`, and any `broadcast_to` calls
- The application base `ApplicationCable::Channel` is a channel unit too, with `metadata.abstract: true`, the way `ApplicationController` is a controller unit

---

### ScheduledJobExtractor

**Included in Woods 2.1:** unique schedule names retain `scheduled:<name>`.
Names shared across scheduler formats become `scheduled:<format>:<name>`, with
a deterministic suffix if that identifier is already a literal task name.
`metadata.task_name` preserves the original name. Ambiguous names within one
format refuse publication; the last generation stays usable. Run a full
extraction to remove dependency-owned components/channels and reconcile these
expanded mailer and schedule identities in an existing index.


**What it captures:** Scheduled job definitions from cron-style config files. Supports multiple scheduling backends.

**Key details:**
- Reads: `config/recurring.yml` (Solid Queue), `config/sidekiq_cron.yml` (Sidekiq Cron), `config/schedule.rb` (Whenever),
  `config/schedule.yml` (format `:sidekiq_schedule`: Sidekiq-Cron's default schedule file, and a common
  separate file for a sidekiq-scheduler schedule), and the `:scheduler: :schedule:` section of
  `config/sidekiq.yml` (format `:sidekiq_scheduler`; a legacy root `:schedule:` and a section for the
  current environment are honoured, and a `config/sidekiq.yml` that never mentions `schedule` is not
  parsed). Both new files take the sidekiq-scheduler shape described below (schedule types, the name
  as class when `class` is omitted); `config/schedule.yml` also selects an environment section like
  the other YAML formats.
- Reads Sidekiq Enterprise periodic registrations (`mgr.register(cron, job_class, options)` inside a
  `periodic` block, format `:sidekiq_periodic`) from `config/initializers/**/*.rb`,
  `config/environments/*.rb` and `config/application.rb` with a static Prism scan; the code is never run.
  Files that never mention `periodic` are not parsed. The block parameter may be named, `_1`, or `it`.
  The job class may be a string or a constant; options are kept in `metadata[:options]`. A computed
  cron keeps the unit with `cron_expression: nil` and its source in `metadata[:cron_source]`, and is
  logged as a warning. A class that is not loaded is logged as a warning and the
  unit is kept with `job_class_resolved: false`. Identifiers are `scheduled:<job_class.underscore>`;
  repeat registrations of one class are numbered `:2`, `:3` by file and line.
- Reads Sidekiq-Cron jobs registered in Ruby (format `:sidekiq_cron_ruby`) from the same sources:
  `Sidekiq::Cron::Job.create(...)`, `Sidekiq::Cron::Job.new(...).save` (directly or through a local
  that is saved), and `load_from_hash(!)` / `load_from_array(!)` with a literal Hash or Array.
  `metadata[:registration]` names the form. String or symbol keys and `class` or `klass` are
  accepted. Identifiers are `scheduled:<name>`, or `scheduled:<job_class.underscore>` with
  `metadata[:name_source]` when the name is computed; a computed class keeps the unit without an
  edge (`metadata[:job_class_source]`); an entry with neither is skipped with a warning. A computed
  argument such as `load_from_hash(YAML.load_file(...))` is not read. Repeats of one name are numbered
  like periodic repeats.
- Reads sidekiq-scheduler schedules set in Ruby (format `:sidekiq_scheduler_ruby`) from the same
  sources: `Sidekiq.schedule = { name => definition }` and `Sidekiq.set_schedule(name, definition)`
  with literal hashes (receiver `Sidekiq`, `Sidekiq::Scheduler`, or `SidekiqScheduler::Scheduler`,
  optionally `.instance`). `metadata[:schedule_type]` is the first of `cron`, `every`, `interval`, `at`,
  `in` present; the `every`/`interval`/`at`/`in` values are kept under keys of the same name.
  `every` and `interval` durations are humanized (`45m` is `every 45 minutes`); `at` and `in` read
  `once at ...` / `once in ...`. The `[cron, options]` form keeps the options in
  `metadata[:cron_options]`. When `class` is omitted and the name is a constant name, the name is the
  class (`metadata[:job_class_inferred]`), as sidekiq-scheduler does.
- Extracts job class name, cron expression, queue, and any arguments
- `metadata[:frequency_human_readable]` describes standard cron lines in words (`0 7 * * *` is
  `daily at 07:00`, `0 8 * * 0` is `weekly on Sunday at 08:00`, `*/15 9-17 * * 1-5` is
  `every 15 minutes from 09:00 to 17:45 on weekdays`, `0 9 * 6 *` is `daily at 09:00 in June`;
  ranges end at the last firing time), including nicknames such as `@daily`,
  a leading seconds field and a trailing time zone. Shapes it cannot describe exactly keep the raw
  expression; `metadata[:cron_expression]` always holds the cron line as written.
- Resolves trusted application `recurring.yml` through Rails' configuration loader,
  including ERB, filename-relative `require_relative`, and YAML aliases. On Rails
  6.0 (before that loader existed), evaluates ERB with its filename and retains
  safe YAML loading of scalars, hashes, arrays and symbols. ERB runs application
  code in the extraction process; index only applications you trust.
- Environment-wrapped task maps select the current Rails environment, including
  custom names; an absent environment falls back to the first section, while an
  explicitly empty section stays empty. Flat task maps remain supported.
- Sidekiq-Cron, `config/schedule.yml` and `config/sidekiq.yml` are safe-loaded YAML (ERB is not
  run); Whenever remains a static DSL scan.
  Invalid YAML/ERB, missing required files and runtime configuration errors are
  logged and omit that schedule file. Source remains the original file text.
- No per-file mapping, so incremental re-extraction re-runs `ScheduledJobExtractor` wholesale whenever one of the schedule files above changes.
  The Ruby config sources and `config/sidekiq.yml` are restart-sensitive: incremental extraction
  refuses them and a full `woods:extract` picks up changed registrations and schedules.

---

### RakeTaskExtractor

**What it captures:** Rake tasks and the Ruby that supports them, from the files named by `config.rake_task_paths` (default `lib/tasks/**/*.rake`, `rake/**/*.rake` and `Rakefile`). Extracts namespaces, task names, descriptions, prerequisites, arguments, the task body, the commands it shells out to, and its support files.

**Key details:**
- Parses with Prism and never runs a rake file. `task`, `multitask`, `file`, `directory` and `rule` are read in every signature form: `task :a`, `task a: :b`, `task :a, [:x] => :b`, `task(:a) { }`, string names, nested namespaces.
- `metadata.kind` is one of `task`, `multitask`, `file`, `directory`, `rule`, `task_class`, `enhancement`, `rake_support`.
- A task reopened in more than one file is one unit, as Rake sees it: the source carries every file, `metadata.defined_in` lists the defining files, and a per-file run yields the same merged unit as a full run. The dependency graph maps every defining and enhancing file to the unit (`source_paths`, `file_map`), so a change to any of them reaches it.
- `Rake::Task["a"].enhance(["b"])` adds a `task_dependency` edge `a` → `b` and lists the file in `metadata.enhanced_in`. A task that is only enhanced (it comes from a gem) still gets a unit, with `kind: "enhancement"`.
- `Rake::Task["x"].invoke` and `.execute` add a `task_invoke` edge.
- A task class (`RSpec::Core::RakeTask.new(:docs)`, `RuboCop::RakeTask.new`) becomes a unit with `metadata.task_class`. A definition inside `if`/`unless` records the predicate in `metadata.conditions`. A class called without a name uses its well-known default (`spec`, `rubocop`, `test`, `yard`, `cucumber`, `rdoc`).
- `task_dependency` edges target the task Rake would resolve from the enclosing namespace; `metadata.task_dependencies` keeps the names as written.
- `metadata.shell_commands` lists the literal commands a body runs through `sh`, `system`, `exec`, `spawn`, `Open3`, backticks, or a helper method that shells out itself. Credentials are redacted first (`RakeShellRedaction`: the `ConfigSourceGuard` passes, then, reading the line as quote-aware shell arguments, credential-named assignments, flags, headers and query parameters, `Bearer`/`Basic` tokens, `-u user:password`, tool password flags such as `mysql -p`, and credential literals inside a quoted JSON body), then each is cut to 200 characters. Shell commands add no edges.
- Ruby files under a configured directory (`rake/lib/**/*.rb`) are `rake_task` units with `kind: "rake_support"`, identified by root-relative path, with `metadata.constants` and `metadata.methods`. A task has a `method_call` or `code_reference` edge to each support file it calls or names. A file another extractor owns is skipped.
- The file is the authority for everything it states literally. The loaded Rake application is consulted only for what a file computes: a task named in a loop (`task "sync_#{name}"`) is indexed, with `metadata.name_source: "runtime"`, when the extracting process loaded that file through Rake. In a process that loaded no tasks, such a definition produces no unit.
- `source_code` is the rake file (or support file) after `ConfigSourceGuard.redact`: credential literals, URL userinfo and private keys are withheld. Parsing reads the raw text.
- No per-file dispatch: any change under a configured path re-runs the extractor wholesale.

---

### MigrationExtractor

**What it captures:** ActiveRecord migration files from `db/migrate` and multi-DB `db/?*_migrate` directories.
Extracts DDL metadata, affected tables, risk indicators, and reversibility.

**Key details:**
- Scans `db/migrate/*.rb` and `db/?*_migrate/*.rb`, which requires a nonempty database name for secondary directories.
  Primary migrations in `db/migrate` keep their bare class-name identifier, such as `CreateEvents`.
  Secondary migrations in `db/<name>_migrate` get a stable `<name>:<ClassName>` ID, such as `billing:CreateEvents`.
  They also record the database name in `metadata[:database]`.
  The prefix keeps same-named migrations across databases distinct without relaxing the collision guard.
- Extracts: tables created/dropped/modified, columns added/removed, indexes, references
- Risk indicators: data migrations (manual SQL or bulk updates), irreversible operations (`remove_column` without type), `execute` calls with raw SQL
- **Table edges resolve against the live schema.** Every table a migration creates, alters, drops or references gets a `via: :migrates` edge to that table's `database_table` unit. A model edge (`via: :table_name` for a changed table, `via: :reference` for a referenced one) is kept only when a model owns the table today, and it names that owner. No class name is derived from a table name, so a migration for a renamed or removed model no longer carries a dangling model edge.
- A named table the live schema does not have (dropped or renamed since) gets no edge and is listed in `metadata[:tables_unresolved]`. Reference and foreign key targets are in `metadata[:tables_referenced]`.
- Table names are read as symbols or strings, with or without parentheses. `create_join_table`, the second table of `add_foreign_key`, and `to_table:` options are read too.
- With more than one database, a name resolves to the table of that name in every database that has it.
- `schema_migrations` and `ar_internal_metadata` are never linked.

**Included in Woods 2.1:** migration identity comes from the actual Ruby
declaration, with the filename's conventional class name selecting among eligible
declarations. Helper classes and closed sibling namespaces cannot rename a
migration or contribute unrelated DDL metadata. Qualified declaration receivers
use verified lexical namespace ownership, including an existing outer or root
namespace; Woods does not prepend the syntactic nesting blindly. A namespace
established earlier in the same source can supply structural evidence. Unknown
receivers, pending autoloads, and unavailable lexical constant tables produce an
explicit ownership diagnostic rather than an invented identity. Leading
`::ActiveRecord::Migration` remains supported. A custom migration base requires
already-loaded runtime ancestry or a same-file structural chain to
ActiveRecord::Migration; unknown custom bases are not guessed. Historical files
are never required or evaluated for discovery. Ambiguous declarations produce an
explicit extraction error, and duplicate identities across files retain the
normal collision guard. Run a full extraction after upgrading to replace any
previously misidentified migration units.

If a qualified receiver cannot be verified, define its namespace before the
declaration in the same source, or make that namespace available through normal
application boot. Use a leading `::` when the receiver intentionally belongs to
the root namespace. Woods will not load a historical migration to discover its
namespace.

**Example output (abbreviated):**

```json
{
  "type": "migration",
  "identifier": "AddStatusToOrders",
  "metadata": {
    "version": "20240115120000",
    "tables_affected": ["orders"],
    "operations": [
      { "type": "add_column", "table": "orders", "column": "status", "column_type": "string" }
    ],
    "reversible": true,
    "risk_level": "low"
  }
}
```

---

### DatabaseViewExtractor

**What it captures:** SQL views from `db/views` following the Scenic gem convention.

**Key details:**
- Only extracts the **latest version** of each view (highest `_vNN` suffix)
- Older versions are skipped
- Records whether the view is materialized and which tables it references
- Each source table gets a `via: :view_source` edge to its `database_table` unit, resolved against the live schema. A `via: :table_name` model edge is kept only when a model owns that table today. A source that is not a live table (another view, a dropped table) gets no edge
- Incremental re-extraction re-runs `DatabaseViewExtractor` wholesale on any `.sql` change under `db/views`, a per-file dispatch could index a version a full extraction drops

---

### DatabaseTableExtractor

**What it captures:** one `database_table` unit per table in the live schema, for every connected database. The connection is asked directly; `db/schema.rb` is never parsed.

**Key details:**
- Identifier: `table:<name>`. With more than one connected database it is `table:<database>.<name>`
- `metadata`: `columns` (name, type, SQL type, null, `has_default`, `default_digest`, plus optional `auto_increment`
  and `virtual` flags when reported), `indexes` (with optional `expression`, `where`, `using`, `type`, `include`,
  `orders`, `opclasses`, and `comment` when reported), `foreign_keys`, `check_constraints`, `primary_key`, `database`,
  `model`, `models`, `model_less`
- Each `foreign_keys` entry includes `{ from_table, to_table, column, primary_key, name }`.
  Unlike model foreign keys, table foreign keys include each of `on_delete` and `on_update` when its reader exists.
  Each action is a string such as `cascade`, `nullify`, or `restrict`, or `null` when no action was declared.
  A missing action reader leaves the key out; that means the action is unknown, not that it has a default value.
  `deferrable` is a string such as `deferred` or `immediate` when reported.
  It is omitted, never `null`, when its reader is unavailable or returns `false` or `nil`.
- `model` is the Active Record class that owns the table, or nil. Inheritance roots own a table; subclasses share it. `model_less: true` marks a table no model owns: a legacy table, another application's table, a join or backup table
- `schema_migrations` and `ar_internal_metadata` are skipped. Views are not tables and get no unit here
- Edges: table → table for each foreign key (`via: :foreign_key`). Inbound: model → table (`via: :table`), migration → table (`via: :migrates`), view → table (`via: :view_source`), external consumer → table (`via: :reads_table`, `via: :writes_table`)
- The unit has no `file_path`. The live schema is its source
- Table units score zero in PageRank and are left out of the hub, orphan, dead-end and cross-database lists. `graph_analysis.json` lists tables no model reads under `unmodelled_tables`
- Incremental runs refresh the entire extractor on changes to schema dumps or files in `db/migrate` or `db/?*_migrate`.
  Changes to files under `app/models` can also trigger this refresh.
  The same refresh re-runs migrations, database views and external consumers.
  A model whose `table` edge then disagrees with the live schema is re-extracted; other models are left alone.
  **A schema change applied with no file change needs a full extraction**
- On Rails 6.0 there is no `connection_db_config`; the database name comes from the pool's connection specification matched against the configured databases. That path is untested in CI

---

### ExternalConsumerExtractor

**What it captures:** other applications that read or write this application's tables, as declared in `config.external_table_consumers` and the optional YAML file named by `config.external_table_consumers_path`.

**Key details:**
- One `external_consumer` unit per declared application, identifier `external:<name>`, with a `via: :reads_table` edge to each table it reads and a `via: :writes_table` edge to each table it writes (`metadata[:tables_read]`, `metadata[:tables_written]`). `dependents` of a table therefore lists the other application
- `metadata[:declared]` is always true: these edges are declared, never observed. `declared_in` names the source, `tables_missing` lists declared tables the live schema does not have, and `woods:validate` warns once per such table
- Emits nothing when nothing is declared
- A malformed declared file emits no units and is reported as an extractor failure. An incremental run then keeps the previously published consumers
- Incremental runs re-run the extractor when the declared file changes, and whenever the table extractor re-runs. A change to the in-process setting needs a full extraction

---

### StateMachineExtractor

**What it captures:** State machine DSL definitions using AASM, Statesman, or the `state_machines` gem.

**Key details:**
- Detects literal DSL declarations in model source; it does not evaluate the DSL or run callbacks
- Extracts states, events, transitions, guard conditions, and callbacks from supported source forms; it does not claim complete dynamic or inherited registry coverage
- **Included in Woods 2.1:** directly declared `state_machines` calls in the selected model class support the default `state` attribute (`state_machine initial: :pending do`), explicit attributes, and parenthesized calls, including multiline arguments. The default produces `Model::state_machine_state`; existing named identifiers remain `Model::state_machine_<attribute>`. Each declaration uses its own block and literal initial state, keeping multiple machines separate. Nested/sibling classes, singleton scopes and deferred/receiver blocks cannot supply another model's machine. Dynamic attribute expressions are not guessed, and dynamic initial-state functions are not called.
- `transition_callbacks` (#796) lists each `before_transition`, `after_transition`, `around_transition` and `after_failure` call as `{ kind, on, from, to, method, block, side_effects }`, read with Prism so a comment is never one. `on`, `from` and `to` are the literal scope (symbols or arrays of symbols, from keywords or a `from => to` pair); `any` stays empty, and any other expression is never evaluated: the field stays empty and is named in `unresolved`. `do: [:a, :b]` and positional method names give one entry per method. A symbol method defined in the model file or an `app/models` concern it includes gets the model callbacks' `side_effects` (columns written against the loaded model's columns, jobs enqueued, services, mailers, operations with their file and line); a block or proc, or a method neither defines, has `side_effects: null` and `unanalysed` (`block`, or `not defined in the model or its concerns`). `callbacks`, one raw DSL line per callback, is deprecated and kept for one release beside it
  until it is removed, no earlier than Woods 2.3.
- A `transition_callbacks` method is read where the loaded class dispatches it, as model callbacks are.
  The analysis source is the model file and the `app/models` concerns it includes or prepends by name.
  A body outside them, including one a `super` reaches, gives `unanalysed: not defined in the model or its concerns`.
  A class that is not loaded gives `unanalysed: class not loaded`; no definition is read by name.
  Same-name definitions on one line are told apart as model callbacks' are.
  When nothing tells them apart, the reason is also `not defined in the model or its concerns`.
- The file method returns an array, like `ScheduledJobExtractor`, so it cannot use incremental file-based dispatch.
  Any `.rb` change under the scanned model directories triggers a wholesale refresh.
  Changes to `db/schema.rb`, `db/structure.sql`, `db/migrate/**` or `db/?*_migrate/**` also trigger a wholesale refresh.
  This keeps the recorded columns written by callbacks aligned with the schema.

---

### EventExtractor

**What it captures:** Event publish/subscribe patterns using `ActiveSupport::Notifications` or Wisper.

**Key details:**
- Two-pass approach: first collects all `publish`/`instrument` calls, then `subscribe`/`on` calls, then merges them
- Scans `**/*.rb` under each `config.event_paths` root (default `app`; see [Event patterns](CONFIGURATION_REFERENCE.md#event-patterns))
- No single-file extraction method, incremental re-extraction re-runs `EventExtractor` wholesale on any `.rb` change under an `event_paths` root (a publish or subscribe site can appear anywhere). Changing the `event_paths` value itself needs one full extraction
- Useful for tracing event-driven flows: "what subscribes to order.created?"
- Each event depends on the class or module that owns each publisher file (`via: published_by`) and each subscriber file (`via: subscribed_by`), so `dependents` of an emitting class lists its events. The owner is the constant the file's autoload path governs, else its first class, else its primary module; a file declaring neither yields no edge. Edge `type` is the generic `class`: the graph resolves targets by identifier
- Application event wrappers are added with `config.event_patterns` (see [Event patterns](CONFIGURATION_REFERENCE.md#event-patterns)). Their `system` label is recorded in `metadata.pattern` / `metadata.systems`, never in the identifier
- **Included in Woods 2.1:** app-owned `metadata.publishers` and `metadata.subscribers` paths, and the same paths in generated source annotations, are relative to `Rails.root`. Their array order, counts and event identifiers stay unchanged. Explicitly scanned paths outside the application remain absolute. Re-extract event units after upgrading: removing the checkout prefix changes existing `source_hash` values once, then identical app sources produce the same annotations and hashes across checkout roots.

---

### CachingExtractor

**What it captures:** Cache usage patterns across controllers, models, and view templates.

**Key details:**
- Scans controllers, models, and `.erb`, `.haml`, and `.jbuilder` view files (`Woods::Extractors::TemplateExtensions::SCANNED`, derived from `ViewTemplateExtractor::ENGINES`, so a newly registered engine is scanned too). Slim views are not scanned.
- Recognizes ERB/HAML `cache_if`/`cache_unless` and jbuilder `json.cache!`/`json.cache_if!` blocks as fragment caching
- Records calls on cache stores a Ruby file obtains itself (`Woods::Extractors::CacheStoreCalls`).
  Store expressions include `X.cache_store(...)` (not `config.cache_store`), `ActiveSupport::Cache.lookup_store(...)`,
  `ActiveSupport::Cache::*Store.new(...)`, and an `||` or `or` expression with a store on either side.
  The scanner follows direct calls, assignments, and helpers that return or forward a known store.
  Their `read`, `write`, `fetch`, `delete`, and `exist?` calls count as low-level caching, like `Rails.cache` calls.
  The result also records `store` (the receiver) and `store_origin` (the binding expression, up to 120 characters).
- Locals follow lexical scope, while instance variables, class variables, and constants are matched by name in the file.
  After a conditional, the scanner keeps a possible cache store from either branch.
  When both branches assign different stores, it reports the first store in source order.
  A loop can carry a store from one iteration to a later read, even through several local assignments.
  The scanner reports each call site once.
  It uses literal counts for integer `times` and literal array `each` or `for` loops without splats.
  Other iterators may skip their blocks, and the scanner cannot infer how often arbitrary methods yield.
  Treat a reported call as a possible use, not proof that a particular input reaches it.
  A rescue clause can see a store from before the protected body or one assigned before a later statement raised.
  The scanner keeps the successful path separate when checking an `else` clause.
  Helper methods and aliases are matched within the same declaration body and receiver side.
  Rails callback blocks such as `after_commit`, `before_save`, and `before_action` look up instance helpers.
  A block that changes `self`, such as `other.instance_exec`, retains captured locals but drops outer helper lookup.
  The scanner does not resolve class reopenings, inherited methods, or dynamic receivers.
- Ignores cache calls inside comments (`Woods::Extractors::CommentBlanking`): Ruby `#` and `=begin`/`=end` in `.rb` and `.jbuilder`, ERB `<%# %>` and `<% # ... %>`, and HAML `-#` blocks and `- # ...` lines. A file whose only cache calls are commented out is not a caching unit. Dependency scans skip comments too, as in every other extractor.
- Extracts: fragment `cache` blocks, `caches_action`, `Rails.cache` `fetch`/`read`/`write`/`delete`/`exist?` calls, TTLs, and cache keys. Expiry calls (`expire_fragment`, `expire_action`) are not read.
- Each `metadata.cache_calls` entry has `type`, `key_pattern`, `ttl`, and `options`, read by parsing that call's own arguments with Prism (`Woods::Extractors::CacheCallArguments`):
  - `key_pattern`: the key expression's source text, truncated to 120 characters. The key after the condition for `cache_if`/`cache_unless`/`cache_if!`. `nil` for `caches_action`, `cache_key`, and `cache_version`.
  - `ttl`: the `expires_in:` expression, literal or not.
  - `options`: `expires_in`, `race_condition_ttl`, `if`, and `unless`, only where the value is a literal (number, string, symbol, boolean, `nil`, or a `1.hour`-style duration).
- `cache_key`, `cache_key_with_version`, and `cache_version` count as cache signals, except a bare identifier inside another cache call's arguments (`json.cache! cache_key do`), which is that call's key
- The `file_type` parameter on `extract_caching_file` defaults to `nil` (auto-detected from path)

---

## Testing & source extractors

### FactoryExtractor

**What it captures:** FactoryBot factory definitions including traits, associations, and lazy attribute blocks.

**Key details:**
- Scans `spec/factories` and `test/factories`
- Produces one unit per factory definition (including trait sub-factories)
- `metadata[:model_class]` and the `:factory_for` edge name the modeled class: an explicit `class:` (a leading `::` is dropped), else the class of the `parent:` factory or of the factory whose block encloses it, else the classified factory name. Parents and `aliases:` resolve across files in a full run
- A nested factory records its enclosing factory as `parent_factory`, with a `:factory_parent` edge
- A file in a factory directory that declares no factory (`FactoryBot.define { after(:build) { ... } }`) is indexed by `TestSupportExtractor` instead
- Useful for understanding test data structure and available factory combinations
- No per-file mapping, so incremental re-extraction re-runs `FactoryExtractor` wholesale on any `.rb` change under the factory directories

---

### TestMappingExtractor

**What it captures:** Test file-to-subject mappings with test counts, describe/context hierarchy, and test framework detection.

**Key details:**
- Scans `spec/` and `test/` directories
- Maps each spec file to its subject class by convention (e.g., `spec/models/user_spec.rb` → `User`)
- The first `describe` or `feature` block names the subject. Only a constant path (`Widget`, `'Ledger::Entry'`) becomes `subject_class` and a `:test_coverage` edge; free text (`'Widget checkout'`) is stored as `metadata[:description]` with no edge. A quoted `feature` title is always a description
- Under `spec/tasks/`, `spec/lib/tasks/`, or `test/lib/tasks/`, a task-shaped string is checked against the application's rake tasks. A task name (`'ledger:rebuild_balances'`) becomes `subject_class` with a `:test_coverage` edge to that `rake_task` unit. A namespace (`'ledger'`) is recorded as `metadata[:rake_namespace]` with one edge per `ledger:*` task. Anything else is a description with no edge
- `test_type` comes from the directory (`:model`, `:controller`, `:request`, `:system`, `:feature`); elsewhere a `feature` block or `type: :feature`/`:system`/`:request` on the first group decides, else `:unit`
- Records test count (`it`, `specify`, `example`, `scenario`; `test "..."` and `def test_` for Minitest) and whether RSpec or Minitest is detected
- Publishes `metadata.examples`: every group and example with its label, 1-based line extent and `focus`/`skip`/`pending` markers, by static parsing of the file (#870). A label is named only where the source states it; interpolated, variable or missing labels are `null` and marked `dynamic`. See [the layout](INDEX_LAYOUT.md#test-examples)
- These directories are outside `app/` so no eager loading is needed

**Test support edges.** References to test support resolve by name to the `test_support` unit that defines them. A name no support file defines yields no edge; the names as written stay in metadata.

| Reference in the test | Edge `via` | Metadata |
|---|---|---|
| `it_behaves_like`, `include_examples`, `it_should_behave_like` | `:behaves_like` | `shared_examples_used` |
| `include_context` | `:includes_context` | `shared_contexts_used` |
| `include HelperModule` (also `extend`, `prepend`) | `:includes_helper` | `helpers_included` |
| A call to a custom matcher (`have_combobox`) | `:uses_matcher` | `matchers_used` |

A target carries one edge: when a test refers to one support file several ways, the first row above that applies wins.

**Route coverage.** In `:feature`, `:system` and `:request` tests, `visit`, `get`, `post`, `put`, `patch`, `delete` and `head` become `:exercises_route` edges to route units, listed in `metadata[:routes_exercised]`:

- A route helper (`visit new_widget_path`, `post widgets_url`) resolves through the live named-route map to the route with that path and the call's verb
- A literal path (`get "/widgets/42"`) is matched the way Rails routes it: the first route, in route order, whose shape fits and whose constraints the request satisfies. An interpolation (`"/widgets/#{widget.id}"`) stands for one segment value; the query string, fragment, format and a trailing slash are ignored
- A subdomain constraint is checked against the subdomains the file names: `host!("shop.example.test")`, a `subdomain:` option, a call to a helper in `config.test_subdomain_helpers` with a literal argument, or any host-shaped string literal in a file that calls `host!`. A file naming several hosts exercises every route one of them decides. A feature or system spec with no host of its own takes the literal `Capybara.app_host` or `default_host` from test support; a request spec never does. A `host!` with a non-literal argument makes the host unknown. Named hosts are file-scoped: a request that sets its own `HTTP_HOST` header is matched against every host the file names
- With the subdomain unknown, a single fully static route (`/settings`) wins over `/:param` and `*glob` routes. A callable `constraints` block is never assumed to pass. A request still undecided is recorded in `metadata[:routes_ambiguous]` as `{ request:, candidates: }` with no edge
- A path inside `redirect_to`, `have_current_path`, `assert_redirected_to` or `assert_current_path` is a claim about a response: recorded in `metadata[:routes_asserted]`, never as exercised
- Unknown helpers, unrouted paths and verbs a path does not accept yield no edge
- Not modeled: segment constraints, the second and later verbs of a multi-verb `match` route, and routes drawn inside mounted engines

**Incremental behavior.** A changed test file dispatches per file. The names and routes a test refers to live in other files, so `TestMappingExtractor` also re-runs wholesale when a test support file, a `.rake` file, or the route table changes. See [INCREMENTAL_EXTRACTION.md](INCREMENTAL_EXTRACTION.md#wholesale-re-runs).

---

### TestSupportExtractor

**What it captures:** The files a test suite is built from that are not tests: helper modules, shared examples and contexts, custom matchers, suite configuration, support classes and scripts.

**Key details:**
- One `test_support` unit per file, identified by its root-relative path (`spec/support/analytics_helpers.rb`)
- Scans `config.test_support_paths`: by default `spec/support/**/*.rb`, `spec/*_helper.rb`, `spec/lib/**/*.rb` and the same three under `test/`. The files `TestMappingExtractor` claims (`spec/**/*_spec.rb`, `test/**/*_test.rb`) are never test support; a `spec/lib/.../x_test.rb` fixture is
- Also indexes a factory-directory file that declares no factory
- A symlink that resolves outside the application root is not read
- Pure source analysis: nothing is loaded or evaluated

**Metadata:**

| Key | Meaning |
|---|---|
| `kind` | The most specific of `shared_examples`, `shared_context`, `matcher`, `helper_module`, `class`, `configuration`, `script` (in that order). A module that only namespaces the file's classes does not count as a helper module |
| `kinds` | Every kind the file has, in the same order |
| `names` | Every name the file defines |
| `shared_examples`, `shared_contexts`, `matchers` | Names as declared (`RSpec.shared_examples`, `shared_examples_for`, `RSpec.shared_context`, `RSpec::Matchers.define`, `define_negated_matcher`, `alias_matcher`) |
| `helper_modules`, `classes` | Qualified constant names declared in the file |
| `methods` | Method names defined in the file |
| `includes` | `config.include`/`extend`/`prepend` lines: `{ module, scope, types }` |
| `included_for` | Test types the file's helper modules are included for by any support file; `["all"]` when an include is untyped |
| `test_framework` | `"minitest"` under `test/`, else `"rspec"` |

**Edges:** a support file links to the support it uses itself, with the same `via` values as test mappings (a configuration file's `config.include AnalyticsHelpers` is an `:includes_helper` edge).

**Incremental behavior.** `included_for` reads every support file, so any change under the configured globs or the factory directories re-runs the extractor wholesale.

---

### LibExtractor

**What it captures:** Ruby files from `lib/`, utility modules, standalone libraries, and infrastructure code.

**Key details:**
- Excludes `lib/tasks/` (covered by RakeTaskExtractor) and generator templates (`generators/**/templates/**/*.rb`), which are ERB with a Ruby extension. Templates appear in `skipped_files.json` with the reason `template`
- A class under `lib/generators/` that inherits from `Rails::Generators::Base` or `Rails::Generators::NamedBase` is a lib unit with `metadata.kind: "generator"`. Other Ruby there is an ordinary lib unit
- File-based scanning; no assumption about class hierarchy
- `parent_class` and the generated Parent annotation describe the selected unit declaration only. Nested or sibling classes cannot supply its parent. An implicit `Object` parent, a dynamic superclass expression, or unparseable source produces `nil`; explicit constant-path parents retain their source names.

**Included in Woods 2.1:** compatible reopened library classes/modules across
files form one typed unit. Matching inferred names alone are insufficient:
conflicting declaration kinds/parents, unresolved constructors and aliases still
refuse ambiguous ownership. Extraction does not require or execute unmanaged
files. The sorted first path remains the compatibility `file_path`; it is a
primary display path, not a claim that every definition resides there.

Aggregates add `metadata.source_contributors_version: 1`, `source_contributors`,
and sorted `defined_in`. Each contributor records its own path, raw-file SHA256,
physical line range and half-open byte range inside the published composite.
Generated headers/separators lie outside those ranges. Per-file facts remain
separate; sorted paths do not establish runtime override order. The unit's
`source_hash` describes the composite. One-file units retain their prior shape.

The graph maps every contributor to the typed owner. Any relevant library edit,
deletion or dependency-triggered refresh reconciles the complete library family
once per batch; direct file extraction also returns the aggregate. This costs
more than re-reading only the primary file, and preserves full/incremental facts.
A contributor read failure prevents publishing a partial aggregate. Supporting
Woods 2.1 writers read library source explicitly as UTF-8 regardless of the
process locale; invalid UTF-8 is logged with the physical source path and still
prevents a partial aggregate.

Git facts remain per contributor: Woods does not fabricate a summed aggregate
commit count or churn rank. A unit-level package is emitted only when every
contributor belongs to the same package. Retrieval package/path scopes require
**all** contributors to match, avoiding disclosure of out-of-scope source.
Run one full extraction after upgrading: source-reference cache format 3 must
be rebuilt, and existing indexes do not yet contain contributor provenance.

Loaded Struct/Data assignments use the [assigned value-class ownership rules](#assigned-value-classes)
to avoid naming sibling files after their shared namespace wrapper.

---

### RailsSourceExtractor

**What it captures:** High-value Rails framework source and gem source files, pinned to the exact versions in `Gemfile.lock`.

**Key details:**
- Reads from `Gem.loaded_specs`, paths depend on the installed gem location
- Indexes selected paths from: `activerecord` (associations, callbacks, validations, relation, enum, transactions), `actionpack` (controller metal, callbacks, rendering, redirecting), `activesupport` (callbacks, concern, configurable, delegation)
- `config.add_gem` is accepted but not implemented; only the fixed framework path list is indexed
- This is what makes framework-specific queries accurate: "what options does `has_many` support?" returns the actual source for the installed Rails version

---

### DocExtractor

**What it captures:** Project documentation as `doc` units, one per Markdown file, so a document is retrievable and a code unit lists the documents that mention it.

**Key details:**
- Roots come from `config.documentation_paths` (default `README.md`, `docs/**/*.md`, `doc/**/*.md`, `CLAUDE.md`, `AGENTS.md`, `.claude/rules/**/*.md`, `.claude/skills/**/*.md`, `.github/**/*.md`), minus `config.documentation_exclude` (changelogs, `node_modules`, `vendor`, `doc/api`, `docs/api`). See the [configuration reference](CONFIGURATION_REFERENCE.md#documentation-paths).
- The identifier is the root-relative path (`docs/setup.md`). A file over 1 MiB is skipped with a logged warning.
- A secret-named file (the same names `ConfigFileExtractor` refuses: `secret`, `token`, `password`, `credential` and so on in the file name) is never read, nor is a symlink whose target is not itself documentation inside the repository. In a Git checkout, ignored and untracked files are skipped.
- A symlink that reaches another indexed document is an alias, not a unit of its own: the target's unit lists it in `metadata.aliases`, and the graph maps the alias path to that unit, so editing through either path re-extracts it. `CLAUDE.md` and `.github/copilot-instructions.md` linked to `AGENTS.md` make one unit, `AGENTS.md`. A relative link to an alias is a `doc_link` to the target, and deleting an alias keeps the target.
- Reads bytes only: one line-based pass finds front matter, ATX and setext headings, fenced and inline code, and link targets. It is not a CommonMark parser; indented code blocks and HTML are read as prose.
- Metadata: `title` (first heading, else the file name), `headings` (level, text, line), `front_matter` (top-level scalar keys), `word_count`, `line_count`, `links`, `mentions`, `mentions_truncated`, `redactions`.
- **Chunks:** one per heading section, with `heading`, `level`, `heading_path`, `anchor`, `start_line` and `end_line` in the chunk metadata. Text before the first heading is its own section. A section over 6,000 characters is split on line boundaries into `section_N_part_M` chunks. A document with a single section stays whole.

**Edges to code.** Inline code spans and fence lines are scanned for four kinds of mention:

| Kind | Example | Resolves to |
|---|---|---|
| `constant` | `Widget::Importer`, `Widget::Importer::LIMIT` | every unit with that identifier, else the longest indexed prefix |
| `path` | `app/models/widget.rb`, `lib/tasks/widgets.rake:12` | every unit defined in that file |
| `rake_task` | `rake widgets:sync`, `bin/rails widgets:sync[1]` | the `rake_task` unit of that name |
| `route` | `GET /widgets` | the `route` unit, or its constrained and numbered variants |

A mention that names an indexed unit becomes a `documents` edge from the document to that unit and is recorded with `resolved: true`. A mention that names nothing stays in `metadata.mentions` with `resolved: false` and produces no edge, so the graph never holds a dangling documentation target. Prose outside code is not scanned. At most 500 distinct mentions are kept per document; `mentions_truncated` says when the cap dropped some.

A relative link to another indexed document becomes a `doc_link` edge. A relative link to a source file becomes a `documents` edge to the units in that file. `metadata.links` records every target with its `kind` (`relative`, `external`, `anchor`), the root-relative `path` it resolves to, and whether it resolved.

Resolution needs the whole index, so it runs as a post-pass after every extractor, in full and incremental runs alike. An unchanged document gains an edge when its target is first indexed and loses it when the target is deleted.

**Graph.** `doc` is listed in `DependencyGraph::DOCUMENTATION_UNIT_TYPES`. Documentation edges are published (`dependents` on a model lists the documents that mention it), but documents take no part in PageRank (they score `0.0`, pass no rank, and are left out of the `pagerank` tool's node count), in the incremental blast radius, or in `graph_analysis.json` (orphans, dead ends, hubs, cycles, bridges).

**Redaction.** Published source passes through the credential shapes of the credential scanner
(`Woods::CredentialScanner`): API keys, tokens, connection strings with a password, PEM private key blocks.
The userinfo of any URL (`https://token@host`, `ftp://user:secret@host`) is then replaced the same way configuration
source is redacted, keeping the scheme and host; a URL without userinfo is untouched.
A front matter key that names a credential (`password`, `token`, `secret`, `api_key`, ...) has its value replaced
whatever its shape.
Headings, mentions, front matter and chunks are read from the redacted text.
`metadata.redactions` counts what was replaced.
This is best effort: it recognizes shapes, so a credential in a form the scanner does not know is published as written.
Keep secrets out of documentation.

---

## How do I enable or disable extractors?

You can't. All 42 extractors always run during a full extraction, there is no opt-in/opt-out mechanism and nothing in the extraction path reads
`config.extractors`. The option is deprecated and will be removed in Woods 3.0:
assigning it warns once and has no effect on which extractors run or what the
retrieval pipeline sees. No selection feature is planned.

`config.add_gem` is in the same state: accepted with a warning, not read by
`RailsSourceExtractor`. There is no shipped way to widen the framework path list.

---

## ExtractedUnit field reference

Every extractor produces `ExtractedUnit` objects with this schema:

| Field | Type | Description |
|-------|------|-------------|
| `type` | Symbol | Unit category, one of the 47 types in `Woods::Extractor::TYPE_TO_EXTRACTOR_KEY`: `:model`, `:controller`, `:service`, `:job`, `:mailer`, `:component`, `:view_component`, `:graphql_type`, `:graphql_mutation`, `:graphql_resolver`, `:graphql_query`, `:serializer`, `:manager`, `:policy`, `:validator`, `:concern`, `:route`, `:middleware`, `:i18n`, `:pundit_policy`, `:configuration`, `:engine`, `:view_template`, `:migration`, `:action_cable_channel`, `:scheduled_job`, `:rake_task`, `:state_machine`, `:event`, `:decorator`, `:database_view`, `:caching`, `:factory`, `:test_mapping`, `:rails_source`, `:gem_source`, `:poro`, `:lib`, `:package`, `:graphql_operation`, `:config_file`, `:route_file`, `:database_table`, `:external_consumer`, `:test_support`, `:js_module`, `:doc` |
| `identifier` | String | Unique key for this unit. Usually the class name (e.g., `"User"`, `"OrdersController"`) or a descriptive string for non-class units (e.g., `"POST /orders"`) |
| `file_path` | String | Relative path to the source file (e.g., `"app/models/user.rb"`). Relative to `Rails.root` after normalization. A gem-owned unit (an engine model such as `ActiveStorage::Blob`, a framework source) keeps its absolute gem path, since nothing under `Rails.root` defines it. |
| `namespace` | String\|nil | Module namespace if the class is nested (e.g., `"Admin"` for `Admin::DashboardController`) |
| `source_code` | String | The full source code, potentially enriched: models have concerns inlined and schema prepended; controllers have a route context header prepended |
| `metadata` | Hash | Type-specific structured data, associations, callbacks, actions, fields, etc. Keys and structure vary by extractor. Model units add `database`, `foreign_keys`, and per-association `from_db`/`to_db`/`disable_joins` (#280). Any app-owned unit under a Packwerk package adds `package` (#280) |
| `dependencies` | Array\<Hash\> | Forward edges: `[{ type: :model, target: "User", via: "belongs_to" }, ...]` |
| `dependents` | Array\<Hash\> | Reverse edges: **populated in Phase 2 (Resolve)**, not Phase 1 (Extract). After Phase 2 every field on a unit is effectively immutable. Shape: `[{ type: :controller, identifier: "OrdersController" }, ...]` |
| `chunks` | Array\<Hash\> | Semantic sub-sections for large units. Each chunk: `{ chunk_index:, identifier:, content:, content_hash:, estimated_tokens: }` |
| `estimated_tokens` | Integer | Approximate token count for `source_code + metadata.to_json` using 4.0 chars/token. Computed, not stored. |

### Serialized JSON fields

When written to disk, units also include:

| Field | Description |
|-------|-------------|
| `extracted_at` | ISO 8601 timestamp of extraction |
| `source_hash` | SHA-256 of `source_code` for change detection |

### Git enrichment fields (`metadata[:git]`)

If the host app is a git repo, the following are added to `metadata[:git]` after extraction.
History is limited to commits reachable from `HEAD` in the past 365 days,
including merged branch history. Unmerged branches, remote refs, and tool
checkpoint refs do not contribute. Commands run against the application root;
when `WOODS_GIT_DIR` is set, `HEAD` belongs to that explicitly selected git
directory. For a linked worktree, select its `worktrees/<id>` directory within
the complete shared Git layout; selecting the shared root instead uses the
primary checkout's HEAD. See the [worktree mount guide](TROUBLESHOOTING.md#git-directory-mounts-for-linked-worktrees).

After upgrading from a version that included all refs, run a full
`woods:extract` to replace previously published git metadata. Incremental
extraction refreshes only the units it rewrites. A commit alone does not
necessarily trigger the source-file watcher; run full extraction when current
Git history is required.

| Field | Description |
|-------|-------------|
| `last_modified` | ISO 8601 date of last commit touching this file |
| `last_author` | Name of the author who last modified the file |
| `commit_count` | Total commit count for this file (past 365 days) |
| `contributors` | Top 5 contributors by commit count: `[{ name:, commits: }]` |
| `recent_commits` | Last 5 commits (`config.git_recent_commits`): `[{ sha:, message:, date:, author: }]`; `sha` is shortened to 8 characters. The complete window, with files and descriptions, is the generation's [commit table](INDEX_LAYOUT.md#commit-table) |
| `change_frequency` | `:new`, `:hot`, `:active`, `:stable`, or `:dormant` (see below) |

`change_frequency` is read from the same 365-day window as `commit_count`:

| Value | Meaning |
|-------|---------|
| `:new` | The file's content first appeared inside the window, and the file has at most two commits |
| `:hot` | Ten or more commits in the last 90 days |
| `:active` | Three or more commits in the last 90 days |
| `:stable` | At least one commit in the last 90 days |
| `:dormant` | No commit in the last 90 days |

A file written before the window and not touched since has `commit_count: 0`, no contributors and `:dormant`.
That is a quiet file, not an uncommitted one: the window holds none of its history.

A file renamed into place inside the window is not `:new` when its content is older.
The history walk reads renames as a deletion and an addition, and reads each commit against its first parent.
A file's creation is the newest commit on `HEAD`'s first-parent chain that adds it.
A file that no commit on that chain adds is not `:new`, whatever a side branch added.
When that commit also deletes a path, it is read again with git's rename detection (`-M`, default similarity).
A rename is followed to the commit that created its source on the rename's own first-parent chain.
When that commit is a merge and not a rename, the file is followed into another parent that holds it.
A parent holds it when the nearest commit touching it on that parent's first-parent chain does not delete it.
If no parent is shown to hold it, the merge may have made it, and the file keeps `:new`.
Only history that reaches the rename counts: a branch that recreated the source elsewhere does not, even once merged.
A source older than the window means the content is too: the file is classified by its counts.
A source created inside the window keeps the file `:new`.
At most eight steps back (renames and merges) are followed; a file reached through more keeps `:new`.
Copies are not followed: a file copied from older content inside the window, then renamed, keeps `:new`.
A commit with no parent in the walk (a shallow clone's oldest commit, or a graft) reads as creating its files.
`commit_count` still counts only the commits at the current name.
The commit table (`git_commits.json`) still lists a renamed path as `added`.

### Full example JSON

```json
{
  "type": "model",
  "identifier": "User",
  "file_path": "app/models/user.rb",
  "namespace": null,
  "source_code": "# == Schema Information\n# id :bigint not null, pk\n# email :string not null\n# created_at :datetime\n#\nclass User < ApplicationRecord\n  has_many :orders\n  validates :email, presence: true, uniqueness: true\nend\n\n# ┌───────────────────────────────────────────────────────────────────┐\n# │ Included from: Searchable                                         │\n# └───────────────────────────────────────────────────────────────────┘\n#   module Searchable\n#     extend ActiveSupport::Concern\n#     ...\n#   end\n# ──────────────────────── End Searchable ───────────────────────────",
  "metadata": {
    "associations": [{ "type": "has_many", "name": "orders", "target": "Order" }],
    "validations": [{ "attribute": "email", "type": "presence", "options": {}, "conditions": {} }, { "attribute": "email", "type": "uniqueness", "options": {}, "conditions": {} }],
    "callbacks": [],
    "scopes": [],
    "inlined_concerns": ["Searchable"],
    "git": {
      "last_modified": "2024-11-20T14:32:00Z",
      "last_author": "Alice",
      "commit_count": 23,
      "change_frequency": "active"
    }
  },
  "dependencies": [
    { "type": "model", "target": "Order", "via": "has_many" }
  ],
  "dependents": [
    { "type": "controller", "identifier": "UsersController" }
  ],
  "chunks": [
    {
      "chunk_index": 0,
      "identifier": "User#chunk_0",
      "content": "# Unit: User (model)\n# File: app/models/user.rb\n# ---\nclass User < ApplicationRecord\n  has_many :orders\n  ...",
      "content_hash": "abc123...",
      "estimated_tokens": 312
    }
  ],
  "extracted_at": "2024-11-21T09:15:00Z",
  "source_hash": "def456..."
}
```
