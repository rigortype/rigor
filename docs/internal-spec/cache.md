# Cache Layer — `Rigor::Cache`

Status: **Stable.**

The schema and persistence backend are fixed by:

- **[`docs/design/20260505-cache-slice-taxonomy.md`](../design/20260505-cache-slice-taxonomy.md)** — per-slot entry shapes, composition rules, cache-key derivation, granularity guidance.
- **[`docs/adr/6-cache-persistence-backend.md`](../adr/6-cache-persistence-backend.md)** — sharded directory of binary entries, file format, atomicity, locking, eviction policy.

## `Rigor::Cache::Descriptor`

Pure, frozen value object with six typed array slots:

```
FileEntry       :: { path: String, comparator: :digest|:stat|:mtime|:kind|:exists, value: String }
GemEntry        :: { name: String, requirement: String, locked: String? }
PluginEntry     :: { id: String, version: String, config_hash: String? }
ConfigEntry     :: { key: String, value_hash: String }
DependencyEntry :: { gem_name: String, gem_version: String, mode: :disabled|:when_missing|:full }
GlobEntry       :: { root: String, pattern: String, value: String, mode: :stat|:names|:kinds }
```

All entries are constructed via keyword arguments and frozen immediately. `FileEntry#new` validates `comparator` against `FileEntry::VALID_COMPARATORS` (`%i[digest stat mtime kind exists]`), `DependencyEntry#new` validates `mode`, and `GlobEntry#new` validates `mode`, each raising `ArgumentError` on an unknown value.

- **`DependencyEntry`** ([ADR-10](../adr/10-dependency-source-inference.md)): keys the opt-in dependency-source-inference cache slice ([`dependency-source-inference.md`](dependency-source-inference.md)) so a lockfile bump or `source_inference:` mode change invalidates only affected gems.
- **`GlobEntry`** ([ADR-60](../adr/60-pre-freeze-plugin-contract-consolidation.md) WD3): built via `GlobEntry.compute`; `mode` selects what the digest covers:
  - `:stat` (default; omitted from `to_h` and canonical bytes): SHA-256 over sorted stat tuples (`"<path>\0<size>\0<mtime_ns>\0<ctime_ns>\0<inode>\n"`), reading zero content bytes ([ADR-87](../adr/87-null-build-floor.md) WD2).
  - `:names` ([#979](https://github.com/rigortype/rigor/issues/979)): hashes sorted matching paths alone (no stat, no content). Used where members carry individual `:stat` `FileEntry` rows (e.g. signature roots) so `git checkout` / `bundle install` does not invalidate unchanged trees.
  - `:kinds` ([#1959](https://github.com/rigortype/rigor/issues/1959)): hashes each matching path with `GlobEntry.lstat_kind` (`:file`, `:directory`, `:symlink`, `:other`, or `:absent`). Used by `IoBoundary#list_directory_kinds` over `path/*` so a file/directory/symlink kind swap invalidates without tracking content.
- **`FileEntry` comparators**:
  - `:stat` (ADR-87 WD1): `value` packs `"<digest> <size> <mtime_ns> <ctime_ns> <inode> <recording_instant_ns>"`. `FileDigest.stat_fresh?` stats first and falls back to `FileDigest.hexdigest` only when the tuple moved or the mtime is not strictly older than the recording instant (racy-window guard). The SHA-256 digest remains the sole change authority (a bare `touch` re-hashes and stays fresh). Allowed only in validation-only descriptors; cache-KEY descriptors MUST use `:digest`. Controlled by `cache.validation` (`auto` default via `CiDetector` → `digest` in CI, `stat` elsewhere; `RIGOR_STRICT_VALIDATION=1` forces `digest`; `RIGOR_CI_DETECT=0` disables CI detection; explicit `stat`/`digest` wins via `Configuration#cache_validation_strict?`, [#190](https://github.com/rigortype/rigor/issues/190)).
  - `:digest`: deterministic content SHA-256.
  - `:mtime`: modification-time comparator.
  - `:kind` ([#1962](https://github.com/rigortype/rigor/issues/1962)): `FileEntry.kind_of` (`"directory"`, `"file"`, `"other"`, `"absent"`), following symlinks, built via `FileEntry.kind(path:)`. At most three stat calls, no digest. Recorded per analysis root, `pre_eval:` entry, and project signature root ([#1977](https://github.com/rigortype/rigor/issues/1977)).
  - `:exists` ([ADR-45](../adr/45-unchanged-project-fast-path.md) WD1 [#577](https://github.com/rigortype/rigor/issues/577), WD1b [#613](https://github.com/rigortype/rigor/issues/613)): `FileEntry::PRESENT` (`"true"`) / `FileEntry::ABSENT` (`"false"`), built via `FileEntry.present(path:)` / `FileEntry.absent(path:)` (`#absent?`). Recorded by `Plugin::IoBoundary#read_file` on missing files and `#file?` / `#directory?` on existence probes. Weakest file row (in-place rewrite stays fresh).

### Constructor, Composition, and Keying

- **`Descriptor.new(files: [], gems: [], plugins: [], configs: [], dependencies: [], globs: [])`**: dups and freezes all slots and the descriptor itself.
- **`Descriptor.compose(*descriptors) -> Descriptor`**: union-by-key per slot:
  - `files` group by `path`, preferring stricter comparator (`:stat > :digest > :mtime > :kind > :exists`; keeping `:stat` and `:digest` apart prevents `Conflict` on mixed-tier inputs). Equal-strictness entries must agree on `value` or `Descriptor::Conflict` is raised.
  - `gems` group by `name` (must match on `requirement`, `locked`).
  - `plugins` group by `id` (must match on `version`, `config_hash`).
  - `configs` group by `key` (must match on `value_hash`).
  - `dependencies` group by `gem_name` (must match on `gem_version`, `mode`).
  - `globs` group by `slot_key` (`root` + `pattern` + `mode`; must match on `value`).
  - Callers treat `Descriptor::Conflict` as "drop this slice, do not reuse".
- **`descriptor.cache_key_for(producer_id:, params: {}) -> String`**: canonical hex SHA-256 incorporating:
  1. `Descriptor::SCHEMA_VERSION` (`23`).
  2. `producer_id`.
  3. Recursively canonicalized `params` (hash keys stringified and sorted, symbols stringified, arrays preserve order).
  4. The descriptor's canonical hash form.
- **`descriptor.to_canonical_bytes -> String`**: UTF-8 binary canonical JSON; slots sorted lexicographically (`configs`, `dependencies`, `files`, `gems`, `globs`, `plugins`), entries sorted by key field.
- **`Descriptor#==` / `#hash`**: compare canonical-byte forms.

Adding a slot kind or comparator requires a `Descriptor::SCHEMA_VERSION` bump.

## `Rigor::Cache::Store`

Filesystem-backed cache store ([ADR-6](../adr/6-cache-persistence-backend.md)).

### `Store.new(root:, read_only: false, max_bytes: nil)`

- `root` (typically `.rigor/cache`) is materialized lazily on first write with `schema_version.txt`.
- `read_only: true` suppresses all writes and disk repairs.
- `max_bytes:` arms the LRU `#evict!` pass (CLI default: 256 MB per [ADR-54](../adr/54-cache-slimming.md) WD3; `nil` leaves unbounded).
- Disk-tier availability is resolved once per `Store` lifetime and memoized. If unavailable, producer blocks still run (and `fetch_or_compute` still memoizes in-process), but no disk I/O is attempted. `fetch_or_validate` and `peek_validated` are **never** memoized in-process.

### Entry Points

- **`store.fetch_or_compute(producer_id:, params:, descriptor:, generation_cap:, serialize: nil, deserialize: nil) { ... } -> Object`**:
  - `producer_id` must match `/\A[a-z][a-z0-9._-]*\z/`.
  - `generation_cap` (`Integer` or `Store::UNBOUNDED_GENERATIONS` = `:unbounded`) is **required** (`ArgumentError` if omitted).
  - `serialize` / `deserialize` default to `Marshal.dump(v).b` / `Marshal.load` and must round-trip. Any `StandardError` in `deserialize` is treated as a cache miss.
  - Yields only on miss.
- **`store.fetch_or_validate(producer_id:, key_descriptor:, generation_cap:, params: {}, serialize: nil, deserialize: nil, on_hit: nil) { ... } -> Object`** ([ADR-45](../adr/45-unchanged-project-fast-path.md)):
  - Keys on `key_descriptor` (stable upfront inputs) and stores a `dependency_descriptor` alongside the value. Block MUST return `[value, dependency_descriptor]`.
  - On hit, validates `dependency_descriptor` via `Descriptor#fresh?` (which returns `false` if `gems`, `plugins`, `configs`, or `dependencies` are non-empty).
  - `SystemCallError` / `IOError` on write is swallowed (returns value, next run recomputes); producer contract violations (non-Marshalable value, non-`String` from custom `serialize:`) raise and abort the run.
  - `on_hit:` (when provided) is invoked with the stored `dependency_descriptor` on a fresh hit before returning. `Plugin::Base#cache_for` uses it to replay rows into `IoBoundary` ([#1558](https://github.com/rigortype/rigor/issues/1558)).
- **`store.peek_validated(producer_id:, key_descriptor:, params: {}, deserialize: nil) -> Object?`** ([ADR-87](../adr/87-null-build-floor.md) WD4):
  - Read-only half of `fetch_or_validate`. Returns cached value on fresh hit, `nil` on miss/stale/unavailable disk. Records hits (for `--cache-stats`), never misses.
  - Used by `Analysis::RunCacheProbe` to serve diagnostics engine-free. Any diagnostic kept out of cache identity must either be reproduced engine-free by the probe or cause the probe to decline ([#428](https://github.com/rigortype/rigor/issues/428)). Ineligible under `--cache-stats` or `--no-cache`. `Runner#stats_for_run` returns `nil` when cache-served.
- **`store.store_validated` / `store.peek_unvalidated` / `store.discard`**:
  - `store_validated(producer_id:, key_descriptor:, generation_cap:, value:, dependencies:)`: unconditional write half of `fetch_or_validate`.
  - `peek_unvalidated(producer_id:, key_descriptor:)`: reads value without validating `dependency_descriptor`; records neither hit nor miss.
  - `discard(producer_id:, key_descriptor:)`: removes one entry (no-op when `read_only`).

### Keying Invariants for Computed Values

Every computed-value cache slot (`analysis.run-diagnostics`, `analysis.incremental-run-diagnostics`, `analysis.run-effects`, `protection.mutation-file-result`, `plugin.source_rbs_synthesizer`, all `plugin.<id>.<producer>`, all five `rbs.*` producers, and `IncrementalSnapshot`) MUST key on:

1. **Engine identity** (`Cache::EngineSource`, [#285](https://github.com/rigortype/rigor/issues/285), [#1009](https://github.com/rigortype/rigor/issues/1009), [#1014](https://github.com/rigortype/rigor/issues/1014)):
   - **Version-pinned** (`<gem_home>/gems/rigortype-<VERSION>` with no `.git`): `EngineSource.identity` returns `nil`; no `engine-source` `ConfigEntry` is added.
   - **Mutable** (checkout, `github:`, `path:`): `EngineSource.key_config_entries` emits an `engine-source` `ConfigEntry` with SHA-256 over root-relative paths and contents of `.rb` under `lib/` and `plugins/`, `.yml` under `data/builtins/` and `data/effects/`, `.rbs` under `data/` and `plugins/*/sig/`.
   - Callers read `EngineSource.process_identity` (memoized once per process).
   - If unreadable, `EngineSource::Unavailable` is raised; callers MUST disable caching for the run (`nil` descriptor for `rbs.*`, `nil` fingerprint for `IncrementalSnapshot`, pre-load probe in `Protection::MutationCache`) rather than falling back to version-only keys.
   - `RbsDescriptor.build` carries `engine-source`; `RbsDescriptor.config_entries` omits it (so `RunCacheKey` adds it once).
2. **Parser identity** ([#4123](https://github.com/rigortype/rigor/issues/4123)):
   - `PluginKeyEntries.config_entries` adds a `project-parse` `ConfigEntry` (SHA-256 of `Source::ProjectParse.cache_identity` = `<Prism::VERSION>:<target_ruby>`) for `plugin.source_rbs_synthesizer` and plugin producers, even on version-pinned trees. `rigor unused` scan cache names both in its header.
3. **Project dependency lockfiles and opted-in gems** ([#564](https://github.com/rigortype/rigor/issues/564), [#1814](https://github.com/rigortype/rigor/issues/1814)):
   - `Analysis::RunCacheKey.descriptor` adds `bundler.lockfile` and `rbs_collection.lockfile` config slots (content SHA-256 or absent sentinel; resolved by `Environment::LockfileResolver.resolve_lockfile_path` and `Environment::RbsCollectionDiscovery.resolve_lockfile_path`).
   - Non-disabled `dependencies.source_inference` gems resolving via `DependencySourceInference::GemResolver.dependency_entries` are added to `dependencies:`.
   - Residual: a gem installed/removed under the bundle root without a lockfile change invalidates on removal (via `sig/*.rbs` rows) but not appearance.

### Read Fault Tolerance

A read silently returns a cache miss (and the next write overwrites) on:
- Missing entry file (including `Errno::ENOENT` between check and open; other `SystemCallError`s still raise).
- Entry shorter than minimum envelope (header + trailer).
- Mismatched magic/format-version header, trailing SHA-256, or malformed varint length.
- `Marshal.load` or custom `deserialize` raising `StandardError`.

The trailing SHA-256 guards against partial writes/FS corruption, not untrusted input ([ADR-2](../adr/2-extension-api.md)).

### Schema-Version Marker

`<root>/schema_version.txt` holds `Store.schema_marker_value` = `"<PAYLOAD_ABI_VERSION>.<Descriptor::SCHEMA_VERSION>.<Store::FORMAT_VERSION>"` (`PAYLOAD_ABI_VERSION` = `Rigor::VERSION`). Checked once per `Store` instance:

- **Writable store**: missing or empty → write current marker, keep entries, disk available; matches → disk available; disagrees → `FileUtils.rm_rf` all children, rewrite marker, disk available; any FS error → disk unavailable for `Store` lifetime.
- **Read-only store**: never writes or deletes; disk available ONLY if marker exists and matches exactly.

### On-Disk Layout, Atomicity, and File Format

```
<root>/
  schema_version.txt
  <producer-id>/
    <ab>/
      <ab1234567890…>.entry   # 2-char shard + 62-char SHA-256 hex suffix
```

- **Write atomicity**: (1) `mkdir -p`, (2) `flock(LOCK_EX)` on destination (`O_CREAT|O_RDWR`), (3) write sibling `<entry>.tmp.<pid>.<rand-hex>`, (4) `fsync` temp file, (5) `rename` over destination, (6) best-effort `fsync` directory, (7) close fd. Failed writes unlink the temp file in `ensure`. Readers do not lock. `schema_version.txt` uses steps 3–5 without locking.
- **Binary entry format** (`Store::FORMAT_VERSION = 5`):
  ```
  "RIGOR\x00\x05"       7 bytes — magic + separator + format version
  varint               byte length of descriptor payload
  descriptor payload   canonical-JSON Descriptor (UTF-8, binary-encoded)
  varint               byte length of value payload
  value payload        zlib-deflated serialized bytes (Zlib::BEST_SPEED)
  sha256               32 bytes — integrity hash over all preceding bytes
  ```

### Compaction (`#evict!`)

No-op on a read-only store. Otherwise runs three passes in order (swallowing FS errors, and following every unlink with a best-effort `Dir.rmdir` on empty shard directories):

1. **Stale temp cleanup** (always runs): unlinks `*.tmp.*` siblings older than 1 hour.
2. **Producer-declared generation cap** (always runs): keeps the newest `generation_cap` entries by mtime per seen producer id (`RbsCacheProducer`: `2`; `Analysis::RunCacheKey::GENERATION_CAP`: `16`; `EFFECTS_GENERATION_CAP`: `16`; `Plugin::Base.producer`: `:unbounded` default; `plugin.source_rbs_synthesizer`: `:unbounded`). Unseen producer ids are left untouched.
3. **Size-based LRU** (runs only when `max_bytes:` is set): sorts remaining `.entry` files by mtime ascending and unlinks oldest until total size `<= max_bytes`.

## `Rigor::Cache::IncrementalSnapshot` (ADR-46)

Persistent per-project blob (`Marshal`, zlib-deflated at `Store::DEFLATE_LEVEL`) backing `rigor check --incremental`. Fault-tolerant: any missing, unreadable, schema-mismatched, fingerprint-mismatched, or corrupt snapshot loads as `nil` and forces a full run. Not pruned by `Cache::Store` (persists until `--clear-cache`).

### Two-Level Gating

1. **Global fingerprint** (`IncrementalSnapshot.fingerprint(configuration:, roots:, explain:)`): SHA-256 over:
   - Engine version + `SCHEMA`, `prism:` (`Prism::VERSION`, [#3562](https://github.com/rigortype/rigor/issues/3562)), `ruby:` (`Analysis::RunCacheKey.running_ruby`, `"#{RUBY_ENGINE} #{RUBY_VERSION}"`, [#4349](https://github.com/rigortype/rigor/pull/4349)), `configuration.to_h` (omits `effects:` and `test_paths:`).
   - Analysis `roots` (not expanded files).
   - Resolved lockfiles (`Analysis::RunCacheKey.resolved_lockfile_paths`, [#1532](https://github.com/rigortype/rigor/issues/1532)) and resolved non-disabled `dependencies.source_inference` gems ([#1814](https://github.com/rigortype/rigor/issues/1814)).
   - Project `.rbs` contents (`signature_paths` or `<root>/sig`), selected `core_root:` `.rbs` contents (`core:` part, [#2517](https://github.com/rigortype/rigor/issues/2517)), installed `rbs collection` gem directories and `.rbs` contents (`collection-sig:` via `RbsDescriptor.signature_file_digest`, [#3468](https://github.com/rigortype/rigor/issues/3468)).
   - `pre_eval:` file contents (absent files digest as absent).
   - Run-mode parts (`explain:true` under `--explain`, [#1533](https://github.com/rigortype/rigor/issues/1533); ADR-116 shadow harness).
   - Mode isolation ([#1867](https://github.com/rigortype/rigor/issues/1867)): plain runs persist to `<cache>/incremental/snapshot.bin`; mode runs persist to `snapshot-<mode digest>.bin` (`IncrementalSnapshot.file_name`).
   - **Other consumers**:
     - LSP (`LanguageServer::ProjectContext#project_diagnostics`, [#1613](https://github.com/rigortype/rigor/issues/1613)) recomputes the fingerprint + `Effects::Identity.digest` on every save round and re-baselines on mismatch or `nil`.
     - `Protection::MutationCache#load_snapshot` reads plain `snapshot.bin`.
     - `rigor type-of` ([#512](https://github.com/rigortype/rigor/issues/512), [#2282](https://github.com/rigortype/rigor/issues/2282)) loads `snapshot.bin` read-only, folds `seed_bundles` via digest check, and seeds `param_inferred_types` from `param_table` only when all configured files and buffers match snapshot digests.
   - Plugins reading external dependency files must use `incremental_state_fingerprint` (snapshot) and `IoBoundary` (run-result slot, [#1652](https://github.com/rigortype/rigor/issues/1652)).
2. **Per-file digests**: computes changed set `ΔF`, re-analyzes `ΔF ∪ dependents[ΔF]` plus files with stale `plugin_reads`, and serves the rest from `Payload#cache`.

### Output Order & Verification

- Cached runs MUST emit diagnostics in the exact order of a full run with the same options ([#1524](https://github.com/rigortype/rigor/issues/1524), [#1541](https://github.com/rigortype/rigor/issues/1541)). `IncrementalSession` passes `served_per_file_diagnostics:` to the narrowed `Runner`, which splices served rows into analysis order before post-analysis streams.
- Two known order departures: (1) a plugin row positioned at another project file is keyed and spliced under the named path; (2) a served path deleted before narrowed expansion is appended after all other files.
- `--verify-incremental` ([#1542](https://github.com/rigortype/rigor/issues/1542)) compares full rows as multisets, then exact order. `--verify-incremental-edits=N` ([#1967](https://github.com/rigortype/rigor/issues/1967), [#2277](https://github.com/rigortype/rigor/issues/2277)) replays `Analysis::EditReplay.edits` (emptied, declaration skeleton, and up to `EditReplay::MAX_DROPS = 2` single-statement drops) via `IncrementalSession#replay_edit` using editor buffers.

### Editor Mode (`--tmp-file` / `--instead-of`)

- `Analysis::BufferBinding` re-spells the logical path onto the matching real path in the analysed set ([#960](https://github.com/rigortype/rigor/issues/960)).
- Change detection uses the buffer's content digest against the snapshot's recorded digest (never the on-disk stat tuple).
- Buffer-bearing sessions MUST NOT write the snapshot back, and decline if no reusable snapshot exists.

### `Payload` (`SCHEMA = 61`)

```
Payload :: Data[
  cache, sources, digests, analyzed,          # per-file diagnostics, read-sets, content digests, analyzed set
  symbol_sources, ancestry_sources,           # ADR-46 method-symbol and class-ancestry dependency edges
  symbol_fingerprints,                        # path -> { "Class#method" => sha256 } under parse context (#3537)
  missing, class_decls, constant_decls,        # name-keyed edges + per-file declared-class / constant-publication census
  seed_bundles,                               # ADR-85 per-file pre-pass contribution (plain data + def-node handles)
  plugin_fact_digest,                         # ADR-88 plugin-fact surface fingerprint
  return_summaries,                           # ADR-89 observed-key return summaries
  param_table,                                # ADR-67 WD6c inferred-param seed table
  effect_collections, effects_identity,       # ADR-103 effects sidecar + identity
  run_level_rows,                             # two replayed run-level inputs
  effect_plugin_digest,                       # #1898 plugin effect-fact digest
  plugin_reads,                               # #1553 path -> plugin Boundary reads
  discovery_digests,                          # #1583 discovered-not-analysed path -> packed stat digest
  plugin_disclosures,                         # #2020 path -> run-scoped plugin rows
  synthetic_surface_digest,                   # #2286 ADR-16 synthetic-method index digest
  pre_eval_publication,                       # #3535 qualified constant name -> exact type key
  header_anchors                              # #3538 nesting name -> fold-settled name
]
```

Older `SCHEMA` blobs load as `nil` (clean cold rebuild, no migration).

#### Name-Keyed `missing` Edges

| Key | Recorded by | Producer / Diff Source |
| --- | --- | --- |
| `class:<last segment>` | Class references (hits and misses, [#639](https://github.com/rigortype/rigor/issues/639)) and `rigor:v1:` candidate lookups ([#3795](https://github.com/rigortype/rigor/issues/3795)) | Symmetric diff of `class_decls` across changed and removed files |
| `defines:<method name>` | `BlockCallTiming.project_defines_anywhere?` ([#1459](https://github.com/rigortype/rigor/issues/1459)), `ErrorInfo.rescue_entry` (`$@` / `backtrace`, [#1967](https://github.com/rigortype/rigor/issues/1967)), `RubyDeprecations#project_defines?` ([#2133](https://github.com/rigortype/rigor/issues/2133)), `Scope#discovered_method?` on hit ([#2121](https://github.com/rigortype/rigor/issues/2121)) | `Incremental.changed_defined_names` (`ScopeIndexer.defined_method_names` over `methods`, `def_nodes`, `singleton_def_nodes`, `deferred_ranges`, [#2184](https://github.com/rigortype/rigor/issues/2184)) |
| `visibility:<class>#<name>`, `visibility:<entry>#*`, `visibility:*#<name>` | `Scope#discovered_method_visibility`, `DefinerResolution` contested-slot & `module_function_row?`, `VisibilityMismatch.private_singleton_candidate?` ([#2134](https://github.com/rigortype/rigor/issues/2134), [#2161](https://github.com/rigortype/rigor/issues/2161)) | `Incremental.changed_visibility_slots` (`ScopeIndexer.visibility_entries` over `method_visibilities`, `contested_discovered_method_visibilities`, non-`:instance` `deferred_ranges`) |
| `global_census:<entry>` | `SpecialGlobalWrite` (`alias:<g>`, `defines:<m>`, `defines_any`, `refines:write`, `refines_any`, `main_mixin`, [#2158](https://github.com/rigortype/rigor/issues/2158)) | `IncrementalSession#global_census_affected` (`Incremental.changed_global_census_keys`) + `global_write_reporters` |
| `mark:<last segment>`, `mark:*` | `Scope#parameter_envelopes_of` ([#1833](https://github.com/rigortype/rigor/issues/1833)), `Inference::SelfCallIvarWrites` ([#2137](https://github.com/rigortype/rigor/issues/2137)) | `IncrementalSession#mark_affected` (`Incremental.changed_class_marks`) |
| `refinement:<method>`, `refinement:*` | `SelfCallIvarWrites#refined?` and all refinement-table consumers ([#2163](https://github.com/rigortype/rigor/issues/2163)) | `IncrementalSession#refinement_affected` |
| `mixin:<qualified name>` | `settle` verdicts on external chain entries ([#1661](https://github.com/rigortype/rigor/issues/1661), [#3005](https://github.com/rigortype/rigor/issues/3005)) | `IncrementalSession#mark_affected` (`Incremental.changed_unpositioned_owners` over `unpositioned_mixins` and `<dynamic>` `ENVELOPE_DYNAMIC_MARK`) |

### Parse Context of a Def Fingerprint ([#3537](https://github.com/rigortype/rigor/issues/3537))

`Inference::ScopeIndexer::ParseContext.of(parse_result)` computes one digest per file (`parse_contexts` in seed bundle) from Prism's parse result:
- `ParseResult#encoding`.
- Source bytes through end of line 2 when starting with a BOM.
- Prefix bytes up to the end of the last honoured magic comment (`frozen_string_literal`, `shareable_constant_value`, `rbs_inline` anywhere; `encoding`/`coding` on lines 1–2). `warn_indent` is excluded.

Both `ParseContext.def_fingerprint(node, context)` and the file's declaration signature fold in this context.

### `discovery_digests` ([#1583](https://github.com/rigortype/rigor/issues/1583), [#2021](https://github.com/rigortype/rigor/issues/2021))

- Runs over path arguments widen discovery to configured `paths:` (plus literal `require_relative` closures via `Analysis::RequireRelativeClosure` for external analysed files, whose walked contributions are marked `possible` per ADR-119 WD3 and fold last without overriding configured slots).
- `discovery_digests` stores packed ADR-87 stat digests (`Runner#discovery_only_file_set`) for discovered-not-analysed files. Any edit, addition, or removal re-baselines the session (declined under editor mode option B). Empty when running over configured `paths:`.

### `plugin_disclosures` ([#2020](https://github.com/rigortype/rigor/issues/2020))

- **Record**: `Analysis::RunDisclosureCredit` attributes `#disclose_once` / `#emit_once` calls to each analysed file in `Analysis::RunDisclosureLedger#to_h` (`files` and `reads`, including `#prepare` reads). Empty batches are omitted.
- **Replay**: rechecks and `--verify-incremental` partitions replay cached files' records, deduplicated by `[plugin_id, key]` (current run wins).
- **Staleness**: if any `[plugin_id, key]`'s `reads` go stale, one live registering file joins the closure with replays withheld; if it drops the key, all other live holders are re-run.
- **Bounds**: keys depending on both external plugin reads and the registering file's own text are unsound until all holders re-run; off-boundary state (`@seen`, direct `File.read`) is contract misuse (ADR-2). Fork workers marshal records back with `plugin_reads`.

### `plugin_reads` ([#1553](https://github.com/rigortype/rigor/issues/1553))

- Maps each analysed file to `FileEntry` / `GlobEntry` rows collected by `Plugin::IoBoundary.attributing` (absolute paths without resolving symlinks; content rows stat through symlinks).
- **Closure & refresh**: stale rows pull the reading file alone into the closure and mark `Recheck#no_change?` false so the refreshed snapshot is saved.
- **Pool**: process-once plugin reads are credited to the first triggering file per worker (conservative over-inclusion).
- **Engine reuse** ([ADR-134](../adr/134-read-ledger.md) WD6/I9, [#3200](https://github.com/rigortype/rigor/issues/3200)): boundary rows (excluding `#open_url`) are captured in open ADR-84 windows and replayed by carrying caches into the served file's attributing sink and enclosing windows. `#prepare` reads are not attributed to files.

### `plugin_fact_digest` — plugin-fact soundness ([ADR-88](../adr/88-incremental-plugin-fact-soundness.md))

Fingerprints the plugin fact surface invisible to `DependencyRecorder`: (a) ADR-9 fact-store publications, (b) ADR-60 producer values, and (c) `Plugin::Base#incremental_state_fingerprint`. A digest change drops the snapshot. Plugins contributing types without (a)/(b)/(c) are named as opaque and disable snapshot reuse.

Values are digested by `Cache::ValueDigest` ([#1574](https://github.com/rigortype/rigor/issues/1574)), which is a pure function of value equality (preserves classes, Hash/Set insertion order, Hash defaults, non-ASCII String encoding, Data/Struct members, exception message/backtrace/cause, ivars; ignores object identity and frozenness; rejects external state, default procs, anonymous classes, or nesting > 256 levels as opaque).

### `synthetic_surface_digest` ([#2286](https://github.com/rigortype/rigor/pull/2286))

Stores `SyntheticMethodIndex#surface_digest` (first-wins `(kind, class, method)` rows with return type, Tier B `origin_module`, plugin id, and synthesized class names; omits call-site path/line; `nil` when empty). Compared post-pre-pass; a mismatch when any file was served re-baselines (reported cold).

### `pre_eval_publication` ([#3535](https://github.com/rigortype/rigor/issues/3535))

Maps each `pre_eval:` published qualified constant name to `Cache::ValueDigest.exact_digest` of its published type (`nil` if unkeyable, `{}` if none; [ADR-134](../adr/134-read-ledger.md) slice F2). Compared post-pre-pass: any moved/missing/`nil` key pulls all served files whose `missing` holds `constant:<last segment>` ([#644](https://github.com/rigortype/rigor/issues/644)) into the closure and re-runs the narrowed pass until convergence. A `nil` payload or untyped runner re-baselines if files were served.

### `header_anchors` ([#3538](https://github.com/rigortype/rigor/issues/3538))

Stores `{nesting name => fold-settled name}` for compact headers re-anchored by the cross-file fold (`{}` when none; [ADR-134](../adr/134-read-ledger.md) slice F4). Compared post-discovery; any mismatch (or `nil` payload) when files were served triggers a full re-baseline over restored seed bundles.

### World's Parts and the Read Audit ([ADR-134](../adr/134-read-ledger.md) slice S2)

- `Rigor::Scope::DiscoveryIndex::WorldRegistry::PARTS` declares every world part and its validator (`fold`, `carried`, `identity`, `external`, `file_derived`, `file_local`, `run_state`), comparable (`:exact` default), and `by:` builder/validator. `WorldRegistry.findings` must be empty.
- `Rigor::ReadAudit` (off unless `RIGOR_READ_AUDIT=1`, `ReadAudit.enable!`, or `ReadAudit.audit { }`; sequential): wraps `DiscoveryIndex` readers in `Scope::DiscoveryView` (`DiscoveryView::ROW_RULES`; `WorldRegistry::RAW_HANDOFFS` bypass views and log whole-table reads), recording `(member, key[, inner])` rows per `DependencyRecorder.record_for` window. `DiscoveryIndex#with` strips views.
- `ReadAudit::Report` and `ReadAudit::Contributors` (`tool/read_audit_census.rb`) verify every keyed row is covered by path or name against ADR-46 edges.

### Carrying Caches ([ADR-134](../adr/134-read-ledger.md) WD5, [#1654](https://github.com/rigortype/rigor/issues/1654))

- **Invariant I6**: a memo hit leaves the consumer's accumulator and every open capture window holding what its miss filed.
- Engine memos whose miss files dependency reads MUST use `Rigor::Analysis::CarryingCache` (`fetch`, `hit?`/`keep`, `forget`; read sets in `CarryingCache::READ_SETS`) or `DependencyRecorder.carry` / `DependencyRecorder.serve` / `DependencyRecorder.replay`.
- Entries stored when `!DependencyRecorder.active?` miss under a recording caller. `pre_eval:` uses a separate run generation.
- Cycle cuts: void-tail walk cuts are forgotten (`CarryingCache.forget`); `Dynamic[top]` recursion-cycle entries are held until the outermost frame's window closes.
- **Carrying caches**: return memo (ADR-84 WD2), class-graph definer memos (`class graph user def`, `class graph typing def`, `class graph singleton def`, `class graph self pure`), `project method defines`, `ancestry non-escaping`, `overridable method gate`, `user class fallback defines name`, `RbsDispatch` ancestor memos (`core stdlib ancestor dispatch`, `mixin ancestor dispatch`), void-tail summary (`void tail origin`, `void tail walk`). Hand-carried memos: `singleton hook verdict`, `resolution chain relevance` (also a carrying cache), `recorded ancestor constant scopes`, `instance def owners`, `subclassing opacity`. Chain edges file via `DependencyRecorder.file_chain_once`.
- **Memo audit (`RIGOR_MEMO_AUDIT`)**: `MemoAudit.check` recomputes hits with reads withheld and records `MemoAudit::CarryMismatch` on missing reads. Exception: `class-mixed view` ([#3831](https://github.com/rigortype/rigor/issues/3831)).

### `return_summaries` — Semantic Propagation Gates ([ADR-89](../adr/89-semantic-propagation-gates.md))

1. **Declaration shape**: per-def signature shape + superclass/include/layout + `parameter_envelopes` ([#992](https://github.com/rigortype/rigor/issues/992)) less the value-use bucket ([#3762](https://github.com/rigortype/rigor/issues/3762)). Declaration-stable files drop ancestry/file-level dependents.
2. **Observed-key return summaries**: per-def `(receiver, args) → return` (splat calls keyed as `(receiver, args, true)`, [#1237](https://github.com/rigortype/rigor/issues/1237)), ADR-56 content-mutation effect set, and `guard_constants` (constant spellings visited by truthiness-hop scan whose last segment is written in the project, preserving leading `::`, [#3186](https://github.com/rigortype/rigor/issues/3186), [#3437](https://github.com/rigortype/rigor/issues/3437)).
   - Return types are compared via `Cache::ValueDigest.exact_digest` ([#3536](https://github.com/rigortype/rigor/issues/3536), [ADR-134](../adr/134-read-ledger.md) WD8; `nil` is unequal to everything). Carrier classes MUST NOT define `marshal_dump` or `_dump`.
   - For each passed pair, rechecks MUST credit skipped symbol dependents with the probe's dependency edges ([#3180](https://github.com/rigortype/rigor/issues/3180), [#3199](https://github.com/rigortype/rigor/issues/3199)), observed callee keys, and `IoBoundary` plugin reads ([#3187](https://github.com/rigortype/rigor/issues/3187)).
   - Pairs whose probe or symbol dependents hold `disclose_once` / `emit_once` rows MUST NOT pass ([#3187](https://github.com/rigortype/rigor/issues/3187)).
   - Summaries are dropped (conservative full dependent re-analysis) when keys exceed `RETURN_SUMMARY_KEYS_PER_DEF` (`8`, [#3116](https://github.com/rigortype/rigor/issues/3116)), `RETURN_SUMMARY_TOTAL_CAP`, when an ADR-84 memo call was refused, or in pool mode.
3. **Source-RBS gate** ([#1536](https://github.com/rigortype/rigor/issues/1536)): seed bundles carry `source_rbs_digest` (`Environment::SourceRbsSynthesis.digest`, omitting WD6/WD12 notices). `Analysis::SourceRbsGate` stamps bundles only when before/after SHA-256 matches content digest; any moved/added/removed synthesized RBS forces a whole-project re-analysis. Reconciles synthesizer set against post-`#prepare` registry; mismatch turns the gate untrusted (`nil` digests).

### `effect_collections` / `effects_identity` / `effect_plugin_digest` ([ADR-103](../adr/103-effect-labels.md) WD13, [#1898](https://github.com/rigortype/rigor/issues/1898))

- `effect_collections` maps each analysed path to its direct `Rigor::Effects::FileCollection`.
- `effects_identity` (`Rigor::Effects::Identity.digest`) gates collections independently of `configuration.to_h`; mismatch drops collections only and forces a baseline.
- `effect_plugin_digest` (`PluginFacts#digest`) is checked post-run; mismatch when collections were served forces a re-baseline. See [`effect-summaries.md` § Caching](effect-summaries.md).

### Run-Level Rows Carried by the Snapshot

`Runner::RunLevelFacts` `replay` declarations ([ADR-116](../adr/116-hot-file-restructuring.md) WD3) — narrowed runs replay only two inputs (changing this list requires bumping `SCHEMA`):

1. **`definition_build_failures`** (`rbs.coverage.definition-build-failed`, [#696](https://github.com/rigortype/rigor/issues/696)): 7-element tuples including frozen `unresolved_type_name_detail` ([#997](https://github.com/rigortype/rigor/issues/997)), the mixin count, and RBS's own message without its position ([#4147](https://github.com/rigortype/rigor/issues/4147)). Entries naming a `virtual:` buffer in the closure or a deleted file are re-demanded via `PoolCoordinator#redemand_stale_failures` / `RbsLoader#redemand_definition` ([#1929](https://github.com/rigortype/rigor/issues/1929)).
2. **`hkt_scan_failure`** (`rbs.coverage.hkt-scan-failed`, [#784](https://github.com/rigortype/rigor/issues/784), [#794](https://github.com/rigortype/rigor/issues/794)).

All other run-level rows (`synthesized-namespace`, `quarantined-signature`, `environment-build-failed`, `inline-rbs-dropped`, `signature-standdown`, `conforms-to`, plugin `prepare` / pool-degraded rows) remain uncached. Known residuals until next full run: (1) vanished demand on a `sig:`-only failure ([#796](https://github.com/rigortype/rigor/issues/796)), (2) virtual-RBS edit not touching a named conflicting buffer or `hkt_scan_failure`, (3) re-derived class whose only demand was removed by the edit ([#2060](https://github.com/rigortype/rigor/issues/2060)).

### Run-Result Key Roots & `analysis.incremental-run-diagnostics` ([ADR-45](../adr/45-unchanged-project-fast-path.md) WD2)

- Plain `analysis.run-diagnostics` uses `RunCacheKey.with_roots` (preserves root order and exact spelling, [#1559](https://github.com/rigortype/rigor/issues/1559)). `RunCacheKey.descriptor` keys on `RbsDescriptor.engine_gem_entries` (`rbs` and `prism`, [#4122](https://github.com/rigortype/rigor/pull/4122)), `config_entry("ruby", running_ruby)` ([#4349](https://github.com/rigortype/rigor/pull/4349)), resolved lockfiles, configuration, engine/schema/explain, and sorted paths.
- `--incremental` writes `analysis.incremental-run-diagnostics` and serves null runs via `Analysis::IncrementalRunSlot.serve`:
  - **Key**: `RunCacheKey.descriptor` (no `template-units`, `explain: false`, `dependencies:` included) + `incremental.roots` (absolute, sorted via `IncrementalRunSlot::Target.normalize_roots`) + `incremental.effects` when effect collection is on (`.effects_entries`, [#3667](https://github.com/rigortype/rigor/issues/3667)).
  - **Value**: `IncrementalRunSlot::Entry(diagnostics, roots, baseline, pinned, reads, snapshot)` (`roots` `.as_written` must match; `snapshot` is `(size, mtime_ns, ctime_ns, inode)`).
  - **Dependency descriptor**: `:stat` per analysed file (`FileDigest.refresh_stat`), `Runner#incremental_slot_rows` (`observed` + `derived`), `baseline`, `pinned`, and per-file `reads`.
  - **Carrying**: rechecks read previous `Entry` via `peek_unvalidated`, carry `baseline`, update `reads` for re-analysed files, drop removed files, and `discard` superseded path-set entries. Writes nothing if previous entry is missing or `snapshot` stat mismatches.
  - **Write guard**: `IncrementalRunSlot::WriteGuard` takes a filesystem-clock tick boundary mark (`TICK_WAIT_LIMIT = 50 ms`) and refuses writes if any watched input/lockfile/gem/root kind moved at or after the mark, or on clock step-back / cross-device stamp / coarse-tick / Windows. Sets `WriteGuard#mark_racy` on `:stat` rows.
  - **Not written** for: editor buffers, pool runs, `--explain`, envelope-active effect runs (`!IncrementalRunSlot.envelope_quiet?`, [#3667](https://github.com/rigortype/rigor/issues/3667)), opaque plugins, unattributed boundary rows, missing session digests (`forget_unbound_digests`), or write-guard refusal.
  - **Not served** under: `--no-cache`, `--verify-incremental`, `--explain`, worker pools, `--coverage`, `--cache-stats`, or `RIGOR_*_TRACE`.

## Bundled RBS Producers & `Rigor::Cache::RbsDescriptor`

### Bundled RBS Producer Contract

All five bundled RBS-derived producers subclass `Rigor::Cache::RbsCacheProducer` and satisfy `_CacheProducer` in [`sig/rigor/cache.rbs`](../../sig/rigor/cache.rbs) (`fetch(loader:, store:)`). Base class behavior: reads `loader.rbs_cache_descriptor` (`RbsDescriptor.build`), calls `store.fetch_or_compute(producer_id: self::PRODUCER_ID, params: {}, descriptor:, generation_cap: self.generation_cap)` yielding to `self.compute(loader)` — or calls `compute(loader)` uncached when descriptor is `nil`. Default `generation_cap` is `2`.

| Class | `PRODUCER_ID` | Output Type | Consumer / Notes |
| --- | --- | --- | --- |
| `Rigor::Cache::RbsConstantTable` | `"rbs.constant_type_table"` | `Hash{String => Rigor::Type}` | `RbsLoader#constant_type` via `Reflection.constant_type_for` / `Environment#constant_for_name`. Uses `each_constant_decl`; drops `Bot`/`RBS::BaseError`; propagates internal errors. |
| `Rigor::Cache::RbsKnownClassNames` | `"rbs.known_class_names"` | `Set<String>` | `RbsLoader#class_known?`. Uses `each_known_class_name`; rescues `::RBS::BaseError` only (not `NameError`/`NoMethodError`/`LoadError`). |
| `Rigor::Cache::RbsClassAncestorTable` | `"rbs.class_ancestor_table"` | `Hash<String, Array<String>>` | `RbsHierarchy#ancestor_names` (top-level-stripped keys). |
| `Rigor::Cache::RbsClassTypeParamNames` | `"rbs.class_type_param_names"` | `Hash<String, Array<Symbol>>` | `RbsLoader#class_type_param_names` (returns `Array.dup`). |
| `Rigor::Cache::RbsEnvironment` | `"rbs.environment"` | `::RBS::Environment` | `RbsLoader.build_env_for(libraries:, signature_paths:, virtual_rbs:)`. Composes with post-translation caches. |

#### `RbsEnvironment` Marshal Patch (`lib/rigor/cache/rbs_environment_marshal_patch.rb`)

- **`RBS::Location`**: additive, idempotent (`_dump` emits `buffer&.name.to_s`; `_load` builds zero-range sentinel `Buffer.new(name:, content: "")`). Preserves buffer name ([#696](https://github.com/rigortype/rigor/issues/696)), drops per-node positions.
- **`RBS::AST::Annotation`** ([#799](https://github.com/rigortype/rigor/issues/799)): custom `marshal_dump` / `marshal_load` preserves `[string, [name, start_line, start_column, end_line, end_column]]` via `Rigor::Cache::AnnotationLocation` so `conforms-to` diagnostics retain source positions.
- **`RBS::AST::Comment`** ([#4118](https://github.com/rigortype/rigor/issues/4118)): custom `marshal_dump` / `marshal_load` preserves `[#string, location]` so `rbs >= 4.3` lazy comments survive content-less buffers for LSP hover/signature help.

### `Rigor::Cache::RbsDescriptor`

- **`RbsDescriptor.build(loader)`** (memoized as `RbsLoader#rbs_cache_descriptor`, [ADR-54](../adr/54-cache-slimming.md) WD4):
  - `gems`: `rbs` (`::RBS::VERSION`) and `prism` (activated gem spec version).
  - `files`: `:digest` entries for `core_root:` (if non-default, [#2517](https://github.com/rigortype/rigor/issues/2517)), `signature_paths`, vendored gem sigs, and core overlay.
  - `configs`: `rbs.libraries` (sorted libraries), `rbs.virtual_rbs` (omitted if empty, ADR-32 WD5), `rbs.core_root` (if non-default), `engine-source` (omitted if version-pinned; raises `EngineSource::Unavailable` → `nil` descriptor).
- **`RbsDescriptor.build_run(loader) -> RunDescriptor`**:
  - Lazy-`files` duck type (`gems`, `configs`, `files`, `globs` only; never composed or hashed).
  - `gems` / `configs` match `RbsDescriptor.config_entries` (plus `RbsDescriptor.engine_gem_entries` and `Environment::BaseLibraries.resolve` [#2946](https://github.com/rigortype/rigor/issues/2946)), without env-only or `engine-source` rows.
  - `files` computes `:stat` entries on first access; `globs` emits `:names` `**/*.rbs` entries per `signature_paths` root ([#979](https://github.com/rigortype/rigor/issues/979)) and omits `data/` trees.

### Run-Descriptor Row Inventory (`Analysis::Runner#build_run_dependency_descriptor`)

| Row | Source | Catches |
| --- | --- | --- |
| `:stat` file, per analysed file | `Runner::DependencyRows.analyzed_file_entries` | Edit to analysed file |
| `:stat` file, per discovered-not-analysed file | `Runner::DependencyRows.discovery_file_entries` ([#684](https://github.com/rigortype/rigor/issues/684)) | Edit to widened discovery file |
| `:stat` file, per `pre_eval:` file | `Runner::DependencyRows.pre_eval_file_entries` ([#352](https://github.com/rigortype/rigor/issues/352)) | Edit to ADR-17 pre-evaluated file |
| `:stat` file, per template read (unit or failure) | `Runner::DependencyRows.template_unit_file_entries` ([#392](https://github.com/rigortype/rigor/issues/392)) | Edit to claimed `.erb`/`.rbx`/… template |
| `:names` glob, per configured root (widened runs) | `Runner::DependencyRows.discovery_glob_entries` ([#1583](https://github.com/rigortype/rigor/issues/1583)) | File appearing under configured root |
| `:names` glob, per claimed `template_globs:` | `template_unit_glob_entries` ([#392](https://github.com/rigortype/rigor/issues/392)) | Template appearing/vanishing |
| `:stat` file, per `.rbs` in sig roots + `data/` | `RunDescriptor#files` → `RbsDescriptor.file_entries` | Edit to signature file |
| `:names` glob, per signature root (`**/*.rbs`) | `RunDescriptor#globs` ([#979](https://github.com/rigortype/rigor/issues/979)) | `.rbs` appearing/vanishing |
| `:kinds` glob, `rbs collection` root (`*/*`) | `RunDescriptor#globs` ([#3481](https://github.com/rigortype/rigor/issues/3481)) | Empty `<gem>/<version>/` appearing/vanishing/kind-swap |
| `:stat` / `:exists` file, per plugin `IoBoundary` read | `IoBoundary#cache_descriptor` ([#577](https://github.com/rigortype/rigor/issues/577)) | Plugin-read/probed file edit or appearance |
| Glob, per plugin-listed directory | `IoBoundary#cache_descriptor` ([#954](https://github.com/rigortype/rigor/issues/954)) | File appearing in plugin-listed dir |
| Served producer dependency rows | `IoBoundary#cache_descriptor` via `cache_for` ([#1558](https://github.com/rigortype/rigor/issues/1558)) | Edit to served producer's input |
| Glob, per producer `watch:` pattern | `Plugin::Base#watch_glob_entries` (ADR-60 WD3) | Edit under producer watch |
| `:kind` file, per analysis root, `pre_eval:`, sig root | `Runner::DependencyRows.root_presence_entries` ([#1962](https://github.com/rigortype/rigor/issues/1962), [#1555](https://github.com/rigortype/rigor/issues/1555)) | Missing root/sig appearing or file/dir swap |

- **Unreadable signatures** ([#3002](https://github.com/rigortype/rigor/issues/3002), [#3469](https://github.com/rigortype/rigor/issues/3469)): `Environment::UnreadableSignature::ERRORS` (`ENOENT`, `EISDIR`, `EACCES`, `ELOOP`, `ENOTDIR`, `ENAMETOOLONG`) record `unreadable` instead of a hex digest across `:stat` rows, `RbsDescriptor.build`, and `IncrementalSnapshot.fingerprint`.
- **Template units**: `RunCacheKey` adds a `template-units` `configs:` slot (omitted when no glob is claimed) hashing claimed globs, compiled unit digests, and failures. Carried `ProjectScan` units ([#1038](https://github.com/rigortype/rigor/issues/1038), [#1047](https://github.com/rigortype/rigor/issues/1047)) reuse only when all plugin templates still validate. The boot-slim probe misses whenever any template glob is claimed.

## CLI Observability

### `--clear-cache`

Removes `.rigor/cache` (relative to cwd) before running. Prints `Cleared cache: .rigor/cache` or `Cache already empty: .rigor/cache`, then runs `check` to completion.

### `--cache-stats`

Prints on-disk inventory (`Store.disk_inventory(root:)`) and runtime counters (`Store#stats`):

```
Cache (root: .rigor/cache)
  schema_version: <PAYLOAD_ABI_VERSION>.<SCHEMA_VERSION>.<FORMAT_VERSION>
  3 entries, 12.4 KiB
    rbs.constant_type_table: 1 entries, 11.0 KiB
    rbs.environment: 2 entries, 1.4 KiB
  this run: 5 hits, 1 miss, 1 write
    rbs.constant_type_table: 5 hits, 1 miss, 1 write
```

- When the cache directory is absent, `schema_version` prints `absent` and the body shows `(empty)`. Under `--no-cache`, `this run:` is omitted.
- **`Store#stats`** returns frozen `{ hits: Integer, misses: Integer, writes: Integer, by_producer: { producer_id => { hits:, misses:, writes: } } }`. `:writes` increments only when the write succeeds.
- **`Store.disk_inventory(root:)`** returns `{ root: String, schema_version: String | nil, total_entries: Integer, total_bytes: Integer, producers: [{ id: String, entries: Integer, bytes: Integer }] }` sorted by `id` (omitting empty subdirectories).

## Diagnostic Provenance

`Rigor::Analysis::Diagnostic` carries `source_family:` (default `Diagnostic::DEFAULT_SOURCE_FAMILY` = `:builtin`) and `qualified_rule`:

```ruby
diagnostic = Rigor::Analysis::Diagnostic.new(
  path: "lib/foo.rb", line: 12, column: 3,
  message: "...", rule: "no-mutation",
  source_family: "plugin.rigor-immutable"
)
diagnostic.source_family   # => "plugin.rigor-immutable"
diagnostic.rule            # => "no-mutation"
diagnostic.qualified_rule  # => "plugin.rigor-immutable.no-mutation"
diagnostic.to_h            # includes both "source_family" and "rule"
```

The runner overwrites `source_family:` with `plugin.<manifest.id>` on plugin diagnostics; `RBS::Extended` emits `:rbs_extended`, the contribution merger `:contribution_merge`, and the plugin loader `:plugin_loader`. `generated.<provider>` is reserved.
