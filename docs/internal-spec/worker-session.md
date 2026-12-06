# Worker Session Protocol

`Rigor::Analysis::WorkerSession` is the per-worker analysis substrate that
makes parallel analysis possible. This page pins the **contract** the
session satisfies — its shareable inputs, its ownership boundary, and the
equivalence guarantee that keeps parallel output identical to sequential.
The concurrency *rationale*, the phase roadmap, and the fork-vs-Ractor
decision are in [ADR-15](../adr/15-ractor-concurrency.md); the
value-object shareability requirement that this protocol depends on is in
[`plugin.md`](plugin.md#concurrency-and-value-object-shareability-adr-15).

## Status

The shipped parallel backend is a **forked persistent worker** pool (the
ADR-15 amendment); the Ractor-isolated pool is the deferred target. The
`WorkerSession` substrate (ADR-15 Phase 4a) is authored so its inputs are
`Ractor.shareable?` — the fork backend uses it today, and the same session
is what a future Ractor pool would wrap in `Ractor.new`.

## Shareable inputs

The constructor accepts only inputs that cross a worker boundary safely:

- `configuration` — a `Rigor::Configuration` (`Ractor.shareable?`).
- `cache_store` — a `Rigor::Cache::Store`, or `nil` to disable caching. A
  fork/Ractor worker MAY build its own `Store` at the shared cache-root
  directory instead of being handed one.
- `plugin_blueprints` — an `Array<Rigor::Plugin::Blueprint>`
  (`Ractor.shareable?`); the per-worker plugin instances are materialised
  from these (see [`plugin.md`](plugin.md#concurrency-and-value-object-shareability-adr-15)).
- `explain` — a Boolean.
- `record_dependencies` — a Boolean (default `false`). When set,
  `#analyze` wraps each file's analysis in an ADR-46 `DependencyRecorder`
  window so the worker captures that file's cross-file reads, drained by
  `#drain_dependencies` alongside `#drain_reporters`. The recorder's own
  disabled fast path makes the unset case free.
- `synthetic_method_index` / `project_patched_methods` /
  `project_scope_seed` — optional, default `nil` / `{}`. These are **not**
  `Ractor.shareable?` (the seed tables carry Prism def nodes), so a Ractor
  pool leaves them unset; the fork backend (which builds the session
  pre-fork on the parent) threads the runner's project-scan results through
  so per-file inference matches the sequential path exactly.
  `source_files` — the analyzed-file set the session's environment is
  built against, threaded for the same equivalence reason.
  `project_scope_seed` is the runner's cross-file pre-pass table set
  (`Runner#project_scope_seed_tables` — the same tables
  `seed_project_scope` applies on the sequential path); a session
  constructed without it cannot resolve calls to methods defined in other
  project files and violates the equivalence contract with false
  `call.undefined-method` diagnostics.
- `locked_gems` — optional, default `nil`. The project's resolved
  `Gemfile.lock` map (`LockfileResolver.locked_gems`), frozen and
  `Ractor.shareable?`. The Ractor backend supplies it because a worker
  cannot run Bundler's parser (see below); `nil` resolves it inside the
  environment build.

### Defaults the constructor reaches

Every input above is optional, and the value the constructor substitutes
for an omitted one is reached **inside the worker** — on the Ractor
backend, inside a non-main Ractor, where a class/module instance variable
may not be written at all and may be read only when its value is deeply
shareable. So a singleton the constructor falls back to (the empty
template-unit index `TemplateUnits.empty`, the empty effect-attribution
table `Effects::Attribution.empty`) **MUST** be eagerly built on the main
Ractor at load time and **MUST** be `Ractor.shareable?`. A lazy
`@empty ||= new(…)` is a class-ivar write: it raises
`Ractor::IsolationError`, and because the raise happens in the
constructor it kills the worker before it analyses anything, on every
project, whatever the run was asked to do — the coordinator then observes
the termination and degrades the whole file set to in-process
re-analysis ([#1055](https://github.com/rigortype/rigor/issues/1055)).

The rule is not confined to the arguments. Anything the constructor
reaches on its way to building the worker's `Environment` is bound by it
too, including `Cache::EngineSource.process_identity`, which
`Environment.for_project` reaches through
`EngineSource.key_config_entries` whenever a source-RBS synthesizer is
wired — which the ADR-93 `rigor-rbs-inline` auto-wire makes every real
CLI run. That memo is a directory walk and cannot be eager-loaded at
require time, so it takes the other shape the rule allows: the
coordinator **MUST** pre-warm it on the main Ractor before spawning the
pool, and the memoised value **MUST** be frozen so the worker's access is
a legal read. A spec suite that pins the synthesizer off does not
exercise this, which is how it reached `master`.

The same rule binds any process-wide table the per-file analysis reaches
later, with one relaxation: a table that **grows** (an intern cache such
as `FactStore::Target.local`'s) cannot be frozen and eagerly shared, so
it MUST be guarded with `Ractor.main?` and the worker MUST take a path
that produces an equal value without the table. That is only sound where
the table is an allocation saving rather than an identity contract.

Constants are bound by the same read rule, and a constant is read far
more often than a class ivar. Every constant under `Rigor` — including
private ones, `class << self` ones, and those of the bundled plugins,
whose classes a worker materialises — **MUST** hold a `Ractor.shareable?`
value. `.freeze` is not enough for a Hash or Array whose elements are
Strings, Arrays, Hashes or lambdas, nor for a computed String
(`File.expand_path(…)`) or a `Regexp.new(…)`; such a constant takes
`Ractor.make_shareable` (or `.freeze`, for a String or Regexp with no
mutable parts) at its definition, which costs nothing per call. A constant
that must stay unshareable — today only `Plugin::Registry::EMPTY`, whose
frozen shell holds per-run memo tables and which no worker reads — is
named with its reason in the allowlist of
`spec/rigor/ractor_readiness_spec.rb`, whose sweep fails on any other
([#1064](https://github.com/rigortype/rigor/issues/1064)).

The plugin classes the constructor materialises from `plugin_blueprints`
are bound the same way. Their DSL declarations live in class ivars and
hold author blocks, so the Ractor coordinator **MUST** make them
shareable on the main Ractor before spawning the pool. A block cannot be
isolated when it reads an outer local holding an unshareable value or has
an unshareable `self` (`Ractor::IsolationError`), or when it assigns an
outer local (`ArgumentError`). For any of the three the coordinator
**MUST** decline the pool with a `pool-degraded` row instead of
spawning workers that die reading them, and **MUST NOT** let the error
escape the run
([#1956](https://github.com/rigortype/rigor/issues/1956); the contract is in
[`plugin.md`](plugin.md#concurrency-and-value-object-shareability-adr-15)).

The rule also binds what the constructor's `Environment` build reads from
outside Rigor. Bundler's `Gemfile.lock` parser reads RubyGems module state
a non-main Ractor may not touch, so a worker **MUST NOT** resolve the
lockfile itself: the Ractor coordinator resolves
`LockfileResolver.locked_gems` once on the main Ractor, makes the map
shareable, and hands it to every worker as `locked_gems:` — the same
value its cache-prewarm environment is built with — the way it hands over
`source_files`. `locked_gems: nil`, which the fork backend and every other
caller pass, resolves inside `Environment.for_project` exactly as before;
the fork backend builds its session on the parent, so it already resolves
there. A resolver that nonetheless meets `Ractor::IsolationError` reports
it as that, not as a malformed lockfile.

## Ownership boundary

The session **owns and never shares** the mutable machinery a run
accumulates:

- the `Rigor::Plugin::Services` bound to the per-worker `Store`;
- the `Rigor::Plugin::Registry` materialised from the blueprints, including
  every plugin instance and its mutable per-run accumulators (discovery
  indexes, reachability sets);
- the `RbsExtended::Reporter` and the dependency-source
  `BoundaryCrossReporter` (both Mutex-bearing and intentionally
  per-worker — the runner merges their entries post-pool via
  `#drain_reporters`, and the recorded dependencies via
  `#drain_dependencies`);
- the `Rigor::Environment`, threaded with the per-worker reporters so
  reporter writes from inference / dispatch accumulate into the worker's
  own state — including its `RbsLoader`, whose per-class RBS
  definition-build failures ride the same drain
  ([#696](https://github.com/rigortype/rigor/issues/696)).

A whole-run condition that only a definition BUILD can observe MUST be
drained out of the workers rather than read off the coordinator's own
loader. Under the pool the coordinator never analyses a file, so its
loader never demands a definition and never reaches the failing build; a
diagnostic wired to it would appear at `--workers=0` and vanish at
`--workers=N`. The coordinator accumulates the union across workers,
deduped by class name: each worker holds its own loader and its own
per-class memo, so a class two workers touched arrives twice and a class
one worker touched arrives once, and neither worker alone is the set the
run hit. This is the drain rule; the diagnostic it carries is normative
in [diagnostic-policy.md](../type-specification/diagnostic-policy.md),
including its companion rule on the other axis — a pool pre-warm resolves
every known class, so what it discovers must not reach the diagnostic
either, or the same project reports differently on a cold cache than on a
warm one.

Every value in the `#drain_reporters` payload MUST be Marshal-clean and
`Ractor.shareable?` — the fork backend ships it home with `Marshal.dump`,
and a raise there kills the worker AFTER its files were analysed, which
the coordinator can only absorb by re-analysing that share in-process and
reporting `pool-degraded`. Source positions therefore travel as
`(path, line, column)` primitives and never as an `RBS::Location`, which
is a C-extension object with no `_dump`; the `RbsExtended::Reporter`'s
record methods take the triple, so no caller can put a location into an
entry ([#785](https://github.com/rigortype/rigor/issues/785),
[#805](https://github.com/rigortype/rigor/issues/805)). The dedup wants
the same shape independently: a coordinator that merged
location-carrying entries would print one row per worker, because an
`RBS::Location` compares equal only against a location over the same
`RBS::Buffer` object and each worker parses its own.

Neither half of the `#drain_reporters` payload is listed by hand
([ADR-116](../adr/116-hot-file-restructuring.md) WD3,
[#1195](https://github.com/rigortype/rigor/issues/1195)). Each reporter
snapshots its own streams (`#snapshot`) and the coordinator replays a
worker's copy through the reporter's own record methods (`#absorb`); the
run-level facts the payload carries are the `:analysis` facts
`Runner::RunLevelFacts` declares, read by the same `RunLevelFacts.drain`
a coordinator-side path applies to the environment it analysed on, and
folded in by each fact's declared merge rule. The session's drains travel
together as one `Runner::WorkerPayload` — the fork child's payload file,
the Ractor worker's `:done` message, and the fork degrade path's harvest
of the parent session — so a new stream or fact changes its reporter or
its declaration, never the pool's merge sites.

Plugin `#prepare` runs **once at construction** so each worker is warm
before its first `#analyze` call; any raise from `prepare` is captured into
`#prepare_diagnostics` for the runner to surface alongside the per-file
stream rather than aborting the worker.

`#drain_trust_refusals` reports the `Plugin::IoBoundary` trust-policy
refusals the session's plugins made since the previous drain, per plugin
([#1900](https://github.com/rigortype/rigor/issues/1900)). Unlike the
other drains it reports only what is new, because the coordinator sums
the drains. The first drain starts after `#init`: every registry runs
`#init`, and the coordinator-side registry reports those reads itself.
The fork backend drains the parent session after `#prepare` and before
forking, so a child that inherits the parent's boundaries does not count
the prepare-time refusals again; each child drains after every file, the
coordinator merges those drains in file order, and it drains a dead
child's slice file by file as the parent re-analyses it. The Ractor backend drains after `#prepare` and after
every file so it can count one worker's prepare refusals and every
file's in file order. These orderings make the first refused path match
the sequential run's except after a Ractor degrade or when a plugin's
`#init` refuses differently per registry; the count and the row's
presence match regardless.

When the pool cannot dispatch workers (no `fork`, or the Ractor backend
without a cache store) it falls back to analysing on the coordinator-side
registry. That registry's `#prepare` is skipped by the pooled pre-pass,
so the fallback MUST run it — once, before building its environment, as
the sequential pre-pass does — and put its rows at the head of the
stream, or every plugin analyses unprepared and its prepare rows and
prepare-time refusals are lost
([#1900](https://github.com/rigortype/rigor/issues/1900)). The rows sit
where the pool backends put their workers' prepare rows, not where a
sequential run puts them (before the pre-eval rows): the run assembles
that pre-file block before analysis, when the fallback has not run yet.

## Equivalence contract

Given identical `(configuration, cache_store, plugin_blueprints)`, the
multiset of diagnostics from `paths.flat_map { |p| session.analyze(p) }`,
plus `#prepare_diagnostics`, plus the drained reporter entries, MUST equal
the corresponding subset of `Rigor::Analysis::Runner#run`'s output — modulo
severity-profile re-stamping, which the session deliberately leaves to the
caller because it is a per-run aggregate concern (see
[severity resolution](../type-specification/diagnostic-policy.md#severity-resolution)).
This is the property that lets the runner shard files across workers
without changing what `rigor check` reports; it is proven by spec.

## Fork pool slices

The fork backend cuts the file list into at most `--workers` slices by
estimated cost, not by count
([#3513](https://github.com/rigortype/rigor/issues/3513)): files are taken
largest `File.size` first and each goes to the slice with the fewest
bytes so far, ties kept in file order; a file that cannot be stat'ed
counts as 0 bytes and is still analysed. Each slice is analysed in file
order, but a slice is not a contiguous run of the file list, so nothing
the coordinator merges may follow slice order. The child records, after
each file, how long each reporter stream is, that file's refusal drain,
and the run-scoped registrations (`disclose_once`, `emit_once`) first made
while analysing it (`Runner::ForkSlices::Marks`, on
`WorkerPayload#file_marks`). A dead child's files are re-analysed on the
parent in file order and marked the same way. The coordinator replays
the pre-file reporter entries of every child and of the re-analysis, then
each file's entries in file order, then each harvest-time remainder, so the reporter rows come
out in the order a sequential run records them. It merges the refusals
and the first-wins registrations the same way, so the kept registration
is the one the earliest registering file made. It keys the path-keyed
dependency, analysis-read, analysis-disclosure and effect tables in file
order.
