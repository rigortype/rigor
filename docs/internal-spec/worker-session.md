# Worker Session Protocol

`Rigor::Analysis::WorkerSession` is the per-worker analysis substrate for parallel analysis. This page pins its shareable inputs, ownership boundary, and equivalence guarantee. Rationale and fork-vs-Ractor decisions live in [ADR-15](../adr/15-ractor-concurrency.md); value-object shareability rules live in [`plugin.md`](plugin.md#concurrency-and-value-object-shareability-adr-15).

## Status

The shipped parallel backend is a **forked persistent worker** pool; Ractor-isolated pools are the deferred target. `WorkerSession` accepts `Ractor.shareable?` inputs so the same substrate works for both.

## Shareable inputs

- `configuration`: `Rigor::Configuration` (`Ractor.shareable?`).
- `cache_store`: `Rigor::Cache::Store`, or `nil` to disable caching (workers MAY build their own `Store` at the shared cache-root directory).
- `plugin_blueprints`: `Array<Rigor::Plugin::Blueprint>` (`Ractor.shareable?`); per-worker plugin instances materialize from these.
- `explain`: Boolean.
- `record_dependencies`: Boolean (default `false`). When `true`, `#analyze` wraps each file in an ADR-46 `DependencyRecorder` window, drained via `#drain_dependencies`.
- `synthetic_method_index`, `project_patched_methods`, `project_scope_seed`, `source_files`: optional (`nil` / `{}`). Not `Ractor.shareable?` (carry Prism def nodes), so Ractor pools omit them while the pre-fork backend threads the runner's project-scan results (`Runner#project_scope_seed_tables`, `source_files`) so cross-file resolution matches sequential runs (omitting `project_scope_seed` causes false `call.undefined-method` diagnostics).
- `locked_gems`: optional (`nil`). Frozen, `Ractor.shareable?` map from `LockfileResolver.locked_gems`. Ractor coordinators MUST supply it because Bundler's parser touches RubyGems module state forbidden in non-main Ractors; `nil` resolves it during `Environment.for_project` (safe in fork parent). A `Ractor::IsolationError` during resolution MUST be reported as such, not as a malformed lockfile.

### Defaults and Ractor read rules

Any omitted argument's fallback or value reached during construction / analysis inside a non-main Ractor MUST obey Ractor isolation:
- **Singleton fallbacks** (`TemplateUnits.empty`, `Effects::Attribution.empty`) MUST be eagerly built on the main Ractor at load time and `Ractor.shareable?` (never lazy `@empty ||= ...`, which raises `Ractor::IsolationError` in constructor and degrades the entire run, [#1055](https://github.com/rigortype/rigor/issues/1055)).
- **Directory-walk memos** (`Cache::EngineSource.process_identity`, reached via `Environment.for_project` when a source-RBS synthesizer is wired) MUST be pre-warmed on the main Ractor before spawning the pool and frozen.
- **Growing intern caches** (e.g. `FactStore::Target.local`) MUST guard writes with `Ractor.main?` and take an allocation-only fallback in non-main Ractors (only sound where value equality, not object identity, is required).
- **Constants** under `Rigor` (including private, `class << self`, and bundled plugin constants) MUST be `Ractor.shareable?` via `Ractor.make_shareable` / `.freeze` (plain `.freeze` on nested containers or computed Strings/Regexps is insufficient). Any intentionally unshareable constant (currently only `Plugin::Registry::EMPTY`, unread by workers) MUST be allowlisted with its reason in `spec/rigor/ractor_readiness_spec.rb` ([#1064](https://github.com/rigortype/rigor/issues/1064)).

## Ownership boundary

Each session **owns and never shares**:
- `Rigor::Plugin::Services` bound to the per-worker `Store`;
- `Rigor::Plugin::Registry` materialized from `plugin_blueprints` (including plugin instances and per-run accumulators);
- `RbsExtended::Reporter` and `BoundaryCrossReporter` (per-worker Mutex-bearing instances drained via `#drain_reporters` and `#drain_dependencies`);
- `Rigor::Environment` threaded with the per-worker reporters (including `RbsLoader`, whose per-class definition-build failures ride the same drain, [#696](https://github.com/rigortype/rigor/issues/696)).

**Drain rules:**
- **Whole-run build conditions:** Conditions observable only during lazy definition builds (e.g. `RbsLoader` build failures) MUST be drained from workers and unioned/deduped by class name on the coordinator (not read from the coordinator's loader, which never analyzes files, and not surfaced from cache pre-warm, which would differ between cold and warm caches; see [diagnostic-policy.md](../type-specification/diagnostic-policy.md)).
- **Marshal & shareability:** Every `#drain_reporters` value MUST be Marshal-clean and `Ractor.shareable?`. Source positions MUST travel as `(path, line, column)` primitives, never `RBS::Location` (C-extension without `_dump`, and `RBS::Buffer`-identity equality breaks cross-worker dedup; [#785](https://github.com/rigortype/rigor/issues/785), [#805](https://github.com/rigortype/rigor/issues/805)).
- **Unified payload:** Reporters implement `#snapshot` / `#absorb`, and `:analysis` run-level facts declare merge rules in `Runner::RunLevelFacts` ([ADR-116](../adr/116-hot-file-restructuring.md) WD3, [#1195](https://github.com/rigortype/rigor/issues/1195)). Drains travel together in `Runner::WorkerPayload`.
- **Plugin `#prepare`:** Runs once at session construction; exceptions are captured into `#prepare_diagnostics` rather than aborting the worker.
- **Trust refusals (`#drain_trust_refusals`):** Reports only *new* `Plugin::IoBoundary` refusals since the previous drain, per plugin ([#1900](https://github.com/rigortype/rigor/issues/1900)). First drain starts after `#init`. Fork backend drains parent after `#prepare` pre-fork, then each child drains per file (and parent drains per file on dead-child re-analysis); Ractor backend drains after `#prepare` and per file.
- **Coordinator fallback:** When no pool dispatches (no `fork`, or Ractor without cache store), the coordinator-side registry MUST run `#prepare` once before building its environment and emit those rows at the head of the stream ([#1900](https://github.com/rigortype/rigor/issues/1900)).

## Equivalence contract

Given identical `(configuration, cache_store, plugin_blueprints)`, the multiset of diagnostics from `paths.flat_map { |p| session.analyze(p) }`, `#prepare_diagnostics`, and drained reporter entries MUST equal the corresponding subset of `Rigor::Analysis::Runner#run` (modulo caller-side severity-profile re-stamping; see [severity resolution](../type-specification/diagnostic-policy.md#severity-resolution)).

## Fork pool slices

The fork backend assigns files to at most `--workers` slices largest `File.size` first (un-stat-able files count as 0 bytes) into the fewest-bytes slice (ties in file order) ([#3513](https://github.com/rigortype/rigor/issues/3513)). Because slices are non-contiguous, each child records per-file `Runner::ForkSlices::Marks` (`WorkerPayload#file_marks`: reporter stream lengths, refusal drain, first-wins `disclose_once`/`emit_once` registrations). Dead-child files are re-analyzed on the parent in file order and marked identically. The coordinator replays pre-file entries, then per-file entries/refusals/first-wins registrations in original file order, then harvest-time remainders, and keys path-keyed tables (dependencies, analysis reads/disclosures, effects) in file order.
