# Cache Layer — `Rigor::Cache`

Status: **Stable.** Defines Rigor's cache descriptors, persistent store ([ADR-6](../adr/6-cache-persistence-backend.md)), run-result cache ([ADR-45](../adr/45-unchanged-project-fast-path.md)), incremental snapshot ([ADR-46](../adr/46-incremental-dependency-graph.md)), bundled RBS producers, and CLI observability.

## `Rigor::Cache::Descriptor`

Frozen value object with six typed array slots (constructed via keyword arguments and validated on construction):

```
FileEntry       :: { path: String, comparator: :digest|:stat|:mtime|:kind|:exists, value: String }
GemEntry        :: { name: String, requirement: String, locked: String? }
PluginEntry     :: { id: String, version: String, config_hash: String? }
ConfigEntry     :: { key: String, value_hash: String }
DependencyEntry :: { gem_name: String, gem_version: String, mode: :disabled|:when_missing|:full }
GlobEntry       :: { root: String, pattern: String, value: String, mode: :stat|:names|:kinds }
```

- **`FileEntry` comparators:** `:digest` (SHA-256), `:stat` (validation-only; packs SHA-256 + stat tuple + recording timestamp per [ADR-87](../adr/87-null-build-floor.md), falling back to digest when moved or racy; controlled by `cache.validation` / `RIGOR_STRICT_VALIDATION` / `RIGOR_CI_DETECT`), `:mtime`, `:kind` (`directory`/`file`/`other`/`absent`), `:exists` (`present`/`absent`).
- **`GlobEntry` modes:** `:stat` (default; sorted stat tuples, zero content bytes), `:names` (sorted matching paths), `:kinds` (`lstat` kinds via `list_directory_kinds`).
- **`Descriptor.compose(*descriptors)`:** union-by-key per slot (`files` prefer `:stat > :digest > :mtime > :kind > :exists`); equal-strictness or key mismatches raise `Descriptor::Conflict` (callers drop the slice).
- **`cache_key_for(producer_id:, params: {})`:** canonical SHA-256 over `Descriptor::SCHEMA_VERSION`, `producer_id`, recursively canonicalized `params`, and sorted canonical JSON (`to_canonical_bytes`). Adding a slot kind or comparator requires bumping `SCHEMA_VERSION`.

## `Rigor::Cache::Store`

Filesystem-backed store (`Store.new(root:, read_only: false, max_bytes: nil)`):

- `read_only: true` suppresses all writes and disk repairs; `max_bytes:` arms LRU compaction (CLI default: 256 MB, [ADR-54](../adr/54-cache-slimming.md)). Unavailable disk degrades to no-op persistence (`fetch_or_compute` still memoizes in-process; `fetch_or_validate` and `peek_validated` never memoize in-process).
- **Entry points:**
  - `fetch_or_compute(producer_id:, params:, descriptor:, generation_cap:, serialize: nil, deserialize: nil) { ... }` — `producer_id` matches `/\A[a-z][a-z0-9._-]*\z/`; `generation_cap` (`Integer` or `:unbounded`) is required; defaults to `Marshal`.
  - `fetch_or_validate(producer_id:, key_descriptor:, generation_cap:, params: {}, serialize: nil, deserialize: nil, on_hit: nil) { ... }` — block returns `[value, dependency_descriptor]`; validates freshness via `Descriptor#fresh?` (always `false` if `gems`/`plugins`/`configs`/`dependencies` are non-empty); invokes `on_hit:` with stored `dependency_descriptor` on fresh hit. FS write errors swallow; contract violations (non-Marshalable/non-String) raise.
  - `peek_validated(...) -> Object?` — read-only hit check (`nil` on miss/stale; ineligible under `--cache-stats` or `--no-cache`).
  - `store_validated(...)`, `peek_unvalidated(...)`, `discard(...)`.

### Keying Invariants

Every computed-value cache slot (`analysis.run-diagnostics`, `analysis.incremental-run-diagnostics`, `analysis.run-effects*`, `protection.mutation-file-result`, `plugin.*`, `rbs.*`, and `IncrementalSnapshot`) MUST key on:
1. **Engine identity (`EngineSource`):** `nil` on version-pinned gem installs; SHA-256 over engine source/data/plugin trees on mutable checkouts. If unreadable (`EngineSource::Unavailable`), caching MUST be disabled for the run.
2. **Parser & runtime identity:** `Prism::VERSION`, `target_ruby`, `rbs` / `prism` gem versions, and running Ruby engine/version.
3. **Lockfiles & opted-in gems:** resolved `Gemfile.lock`, `rbs_collection.lock.yaml`, and non-disabled `dependencies.source_inference` entries.

### Persistence Format, Atomicity, Fault Tolerance, and Compaction

- **Schema marker:** `<root>/schema_version.txt` stores `"<Rigor::VERSION>.<Descriptor::SCHEMA_VERSION>.<Store::FORMAT_VERSION>"`. On mismatch, writable stores purge and recreate `<root>`; read-only stores disable disk access.
- **Layout & binary format:** `<root>/<producer-id>/<2-hex>/<62-hex>.entry` containing `"RIGOR\x00\x05"` + varint + canonical JSON descriptor + varint + zlib-deflated value + trailing 32-byte SHA-256.
- **Write atomicity:** `flock(LOCK_EX)` on destination → write sibling `*.tmp.*` → `fsync` → `rename` → best-effort dir `fsync`. Readers are lock-free.
- **Read fault tolerance:** Missing/truncated files, magic/checksum mismatches, or `StandardError` during deserialization silently degrade to a cache miss.
- **`#evict!` (writable only):** (1) unlink `*.tmp.*` > 1 hour old, (2) keep newest `generation_cap` entries per seen producer, (3) LRU unlink oldest `.entry` files until total size `<= max_bytes`.

## `Rigor::Cache::IncrementalSnapshot` ([ADR-46](../adr/46-incremental-dependency-graph.md))

Persistent compressed `Marshal` snapshot backing `rigor check --incremental`. Any missing, schema-mismatched, fingerprint-mismatched, or corrupt snapshot loads as `nil` and triggers a cold full run.

1. **Two-level gating:**
   - *Global fingerprint:* hashes engine/schema/Prism/Ruby versions, `configuration.to_h` (excluding `effects:` and `test_paths:`), analysis roots, lockfiles, `source_inference` gems, project/collection/`core_root:` `.rbs` contents, `pre_eval:` contents, and run-mode flags (isolated per mode).
   - *Per-file digests & dependency closure:* re-analyses `ΔF ∪ dependents[ΔF]` plus files with stale `plugin_reads` and serves unchanged files' diagnostics in exact full-run order (`--verify-incremental` asserts multiset + order parity).
2. **Editor mode (`--tmp-file` / `--instead-of`):** matches buffer digests (never stat tuples), declines if no reusable snapshot exists, and MUST NOT overwrite the snapshot.
3. **Carrying caches & read ledger ([ADR-134](../adr/134-read-ledger.md)):** Every memo whose miss files ADR-46 dependency edges MUST preserve those edges on hit (`CarryingCache` / `DependencyRecorder.carry`, invariant I6) so narrowed rechecks record identical closures. Entries stored outside a recording window miss when recording is active.
4. **Semantic propagation & soundness gates:**
   - *Declaration shape & observed-key return summaries ([ADR-89](../adr/89-semantic-propagation-gates.md)):* files with unchanged declaration shapes and observed `(receiver, args) -> return` digests skip dependent re-analysis (crediting skipped dependents with probe edges/reads; capped per def and disabled for `disclose_once`/`emit_once` holders or pool mode).
   - *Source-RBS, `pre_eval:`, synthetic-surface, and header-anchor gates:* post-pre-pass digest mismatches force full or closure re-runs.
   - *Plugin-fact soundness ([ADR-88](../adr/88-incremental-plugin-fact-soundness.md)):* `ValueDigest` fingerprints ADR-9 facts, `.producer` values, and `#incremental_state_fingerprint`. Plugins contributing types without any of these disable snapshot reuse.
5. **Run-level diagnostics:** Only `rbs.coverage.definition-build-failed` and `rbs.coverage.hkt-scan-failed` replay across narrowed runs; all other run-level rows remain uncached.
6. **`analysis.incremental-run-diagnostics`:** Serves null `--incremental` runs from `:stat` rows guarded by `WriteGuard` (50 ms tick-boundary check). Never written for editor buffers, pool runs, `--explain`, envelope-active effects, opaque plugins, or racy writes; never served under `--no-cache`, `--verify-incremental`, `--explain`, pools, `--coverage`, `--cache-stats`, or `RIGOR_*_TRACE`.

## Bundled RBS Producers & Observability

- **Producers (`RbsCacheProducer`):** `rbs.constant_type_table`, `rbs.known_class_names`, `rbs.class_ancestor_table`, `rbs.class_type_param_names`, and `rbs.environment` (default `generation_cap: 2`). `rbs.environment` patches `Marshal` on `RBS::Location` (preserving buffer name, dropping positions), `RBS::AST::Annotation`, and `RBS::AST::Comment`.
- **CLI:** `--clear-cache` purges `.rigor/cache` before running; `--cache-stats` prints `Store.disk_inventory(root:)` and `Store#stats` (`hits`, `misses`, `writes`, `by_producer`).
