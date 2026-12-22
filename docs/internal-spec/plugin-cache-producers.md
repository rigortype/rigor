# Plugin-side Cache Producers

Status: **Normative.** Pins the plugin-author surface for declaring cached producers: `Plugin::Base.producer`, `Plugin::Base#cache_for`, automatic `PluginEntry` attachment, and the `plugin.<manifest.id>.` cache-id sandbox. Working decisions live in [ADR-7 § "Slice 6"](../adr/7-v0.1.0-slice-decisions.md); when this document disagrees with the ADR, the ADR binds.

## Architecture overview

Rigor's persistent cache (ADR-6) is a sharded directory of binary entries keyed by `(producer_id, params, descriptor)`:

- **DSL + helper hybrid:** `Plugin::Base.producer` declares the id and serialiser pair; `Plugin::Base#cache_for` executes the round-trip without manual `Cache::Descriptor` construction.
- **Auto-attached `PluginEntry`:** `cache_for` attaches a per-plugin `PluginEntry` template `(id, version, config_hash)` to enforce plugin id, version, and config isolation.
- **Namespace sandbox:** Plugin-declared producer ids are auto-prefixed `plugin.<manifest.id>.` to isolate them from built-in (`rbs.*`) and sibling-plugin producers.

## Public surface (drift-pinned)

### `Rigor::Plugin::Base.producer(id, watch: nil, serialize: nil, deserialize: nil, generation_cap: :unbounded, &block)`

Class-level DSL that registers a producer:

- **Execution:** The block runs via `instance_exec` on the plugin instance (`io_boundary`, `services`, `manifest`, `config` in scope) and receives the call-site `params` Hash, which mixes into the cache key via `Cache::Descriptor#cache_key_for`.
- **Pure return value:** The block MUST return everything it produces in its value. A cache hit skips the block and all side effects (instance variables, disclosures); anything needed on warm runs (such as parse errors to disclose) must travel in the returned value (#1954).
- **`watch:` (ADR-60 WD3):** Declares glob coverage for directory additions/removals. Accepts a static `Array` of `[roots, pattern, ...]` tuples (`roots` is a `String` or `Array<String>`), or a `Proc` evaluated via `instance_exec` on the plugin instance at `cache_for` time. Each `(root, pattern)` becomes a `:stat` `Cache::Descriptor::GlobEntry` (never `:names`, see [`cache.md`](cache.md) § "Slot entries") so additions, removals, and content changes all invalidate.
- **`generation_cap:`:** Controls how many entry generations survive `Cache::Store#evict!` compaction (see [`cache.md`](cache.md) § "Compaction"). Defaults to `Cache::Store::UNBOUNDED_GENERATIONS` (size-based LRU only). Whole-project content-keyed producers should declare a small positive `Integer`. Any other value raises `ArgumentError` at class-definition time.
- **`serialize:` / `deserialize:`:** Applied to the producer's return value (wrapping the stored `[value, dependency_descriptor]` pair). Defaults to `Marshal.dump` / `Marshal.load`; non-Marshal-clean return values (e.g. `RBS::Location`, `IO`) MUST supply custom callables.
- **`Plugin::Base.producers`:** Returns a frozen `{ id => entry }` snapshot. Inherited producers from a superclass are not surfaced.

### `Rigor::Plugin::Base#io_boundary`

Memoised per-plugin `Rigor::Plugin::IoBoundary` (see [`plugin-trust.md`](plugin-trust.md)). Under ADR-60 WD3 record-and-validate, the boundary snapshot is captured **after** the producer block runs, capturing all reads discovered during computation:

- `#read_file(path)` → `:stat` `FileEntry` (or `FileEntry.absent` on `ENOENT`/`ENOTDIR`).
- `#file?(path)` / `#directory?(path)` → `:exists` `FileEntry` (`present` / `absent`, nothing on kind mismatch).
- `#list_directory(path)` → `:stat` `GlobEntry` over `path/*`.
- `#list_directory_kinds(path)` → `:kinds` `GlobEntry` over `path/*`.
- `#glob(root, pattern)` → `:names` `GlobEntry` over `(root, pattern)` (membership only).
- `#open_url(url)` → `ConfigEntry` keyed `"url:#{url}"` with SHA-256 body hash; makes the entry never-fresh so URL-fetching producers recompute every run.

`Plugin::Base#glob_descriptor(roots, *patterns)` is **private** (ADR-60 WD3); use `watch:` instead.

### `Rigor::Plugin::Base#cache_for(producer_id, params: {}, descriptor: nil)`

Returns a callable that executes the cache round-trip through `Cache::Store#fetch_or_validate` (ADR-45):

- **Hit / miss & replay (#1558):** On hit, returns the cached value and replays its stored dependency rows into `io_boundary` via `IoBoundary#replay` (`on_hit:`). On miss, runs the producer block, records a fresh entry, and replays evaluated `watch:` rows into `io_boundary`. Because `io_boundary` accumulates for the run, all dependency rows reach both the ADR-45 run-result descriptor ([`cache.md`](cache.md) § "The run-descriptor row inventory") and any downstream producer computed on the same instance. Replayed rows merge by `IoBoundary` precedence without altering cache keys.
- **`--no-cache`:** When `services.cache_store` is `nil`, the callable bypasses the cache and runs the producer block every time.
- **Storage layout:** Producer ids are auto-prefixed `plugin.<manifest.id>.` — e.g. `:schema_table` on `manifest.id = "rails"` stores at `<root>/plugin.rails.schema_table/<2-prefix>/<62-suffix>.entry`.
- **`descriptor:` kwarg:** Supplies extra `Cache::Descriptor` rows for **identity** inputs belonging in the cache *key* (e.g. `GemEntry` pins, `ConfigEntry` for external state). Composed via `Cache::Descriptor.compose` with the auto-built `PluginEntry` template; slot conflicts raise `Cache::Descriptor::Conflict`. `IoBoundary` read history never enters the key.

## Cache descriptor composition

`Plugin::Base#cache_for` separates identity inputs from read dependencies:

| Descriptor | Contents |
| --- | --- |
| **Key descriptor** | `PluginEntry` template `(id, version, config_hash)` (SHA-256 of canonicalised config: sorted keys, recursive Symbol → String) + `engine-source` row ([`cache.md`](cache.md)) + `project-parse` row (Prism version & `target_ruby`, #4123) + optional `descriptor:` extras + `params:` hash (via `Descriptor#cache_key_for`). |
| **Dependency descriptor** | Recorded post-compute; re-validated via `Descriptor#fresh?`. Contains `IoBoundary` rows accumulated on the instance so far (including earlier producers, #1558) plus evaluated `watch:` `GlobEntry` rows. |

## Invalidation contract

```ruby
class MyRailsPlugin < Rigor::Plugin::Base
  manifest(id: "rails", version: "0.1.0")

  # Single named file: the in-block read is captured; no watch: needed.
  producer :schema_table do |params|
    schema = io_boundary.read_file(params.fetch(:schema_path))
    parse_schema(schema, params.fetch(:table))
  end

  # Directory glob: watch: covers additions/removals. The Proc is
  # instance_exec'd at cache_for time, so #init-derived roots are in scope.
  producer :model_index, watch: -> { [[@model_search_paths, "**/*.rb"]] } do |_params|
    ModelDiscoverer.new(io_boundary: io_boundary, search_paths: @model_search_paths).discover
  end

  def schema_for(table)
    producer_value(:schema_table, params: { schema_path: "db/schema.rb", table: table })
  end
end
```

- **Convenience helper:** `producer_value(id, params:)` (ADR-60 WD4) runs `cache_for` with a nil-inclusive memo and `StandardError` rescue (`producer_error(id)` exposes the error). Use `cache_for(id).call` directly if custom `rescue` handling is needed.
- **Mandatory boundary reads:** Every project file a plugin reads, lists, or probes (in `#prepare` or a producer block) MUST reach a row via `IoBoundary` or a `watch:` glob. Plain `File.read`, `Dir.glob`, or `Prism.parse_file` record nothing and cause stale cache hits.
  - Membership-only `#glob` rows require `#read_file` on each match whose content affects the result (`rigor-dry-schema`, `rigor-dry-validation`, `rigor-graphql`, `rigor-actionpack`, `rigor-activejob`, #1803).
  - `rigor-ffi`'s `:ffi_catalog` walks the root via `#list_directory_kinds` (skipping `vendor/` and symlinks) and `#glob("**/*.rb")` (#1959), reading only regular files (#2113). *Known gap:* a non-regular entry (fifo, socket, directory named `*.rb`) records no `#file?` row, and a nested entry is covered only by `:names`, so a nested non-regular file becoming a regular file (or a top-level symlink target changing kind) leaves the walk fresh.
  - `spec/docs/plugin_io_boundary_spec.rb` performs a lexical check on `plugins/*/lib` for common raw I/O calls (`File.read`, `Dir.glob`, `Pathname(...).read`, `open(`, `YAML.load_file`, …).
- **Same-plugin vs cross-plugin composition:**
  - Consuming another producer on the **same** plugin requires no extra declaration; its rows stay in `io_boundary` (#1558).
  - Consuming another plugin's fact (`read_fact`) **MUST** key on a digest of that fact via `descriptor:`, because `services.fact_store` carries no dependency rows from the publisher's boundary:

```ruby
table = read_fact(plugin_id: "schema-source", name: :schema_table)
fact_row = Rigor::Cache::Descriptor::ConfigEntry.new(
  key: "fact:schema-source:schema_table",
  value_hash: Digest::SHA256.hexdigest(Marshal.dump(table))
)
cache_for(:model_index, descriptor: Rigor::Cache::Descriptor.new(configs: [fact_row])).call
```

### `Rigor::Plugin::Base#incremental_state_fingerprint` — the `--incremental` fact surface ([ADR-88](../adr/88-incremental-plugin-fact-soundness.md))

The `--incremental` snapshot's `plugin_fact_digest` ([`cache.md` § IncrementalSnapshot](cache.md#plugin_fact_digest--plugin-fact-soundness-adr-88)) covers every cross-file value a cached diagnostic can depend on via three channels: ADR-9 fact-store publications (automatic), `producer` values (automatic), and this **optional** hook for internal catalogs not covered by the first two:

```ruby
class MyPlugin < Rigor::Plugin::Base
  # Return a stable, Marshal-clean value that CHANGES when this plugin's
  # cross-file contribution surface changes, and is STABLE when it does not.
  def incremental_state_fingerprint
    catalog_digest
  end
end
```

Contract:
- **Optional:** Consulted via `respond_to?`; no default on `Plugin::Base`.
- **Per-file-only plugins:** Plugins whose contributions derive solely from each analysed file's own content should define this hook returning a **stable sentinel string** (e.g. `"per-file-lets"`), keeping them incremental-capable (as `rigor-rspec`, `rigor-minitest`, `rigor-mangrove`, `rigor-railties`, and `rigor-activesupport-core-ext` do). `rigor-ffi` returns its detected `:ffx` / `:ffi` target instead.
- **Boundary reads required:** Run-result caches answer unchanged runs without loading plugins or calling this hook; any project files the hook depends on MUST be read through `IoBoundary` (`#read_file` for content, not just `#glob`, #1652).
- **Opaque fallback:** A plugin registering `dynamic_return` / `narrowing_facts` with none of the three channels makes the snapshot un-reusable and degrades `--incremental` to full analysis.
- **Value digest (`Cache::ValueDigest`, #1574):** All three channels are digested by value. Unreadable values (Proc, IO, Hash with default proc, anonymous class instance, cyclic structure) or raising hooks mark the plugin opaque and are named in `--incremental` output. Store state in plain values, `Data`, `Struct`, exceptions, or regular ivars — not ivars on `String`/`Array`/`Hash` or `extend`ed modules.
- **`--verify-incremental`:** Surfaces stale hooks as byte mismatches.

## Cache-id sandbox

`Plugin::Base#cache_for` rewrites `id` to `plugin.<manifest.id>.<id>`, within `Cache::Store::VALID_PRODUCER_ID = /\A[a-z][a-z0-9._-]*\z/`. Entries are attributed per plugin in `rigor check --cache-stats`.

## Boundaries and eviction

- **Single-machine:** Per ADR-6, caches are single-machine only.
- **LRU eviction (ADR-54 WD3):** Plugin-side producer entries live in the shared `Cache::Store` (`cache.max_bytes` default: 256 MB; `null` for unbounded) and are reaped by mtime via `#evict!` alongside `rbs.*` entries. `--clear-cache` purges all entries.
