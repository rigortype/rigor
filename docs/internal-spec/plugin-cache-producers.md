# Plugin-side Cache Producers (slice 6)

Status: **v0.1.0 slice 6 normative.** Pins the plugin-author
surface for declaring cached producers — the
`Plugin::Base.producer` DSL, `Plugin::Base#cache_for` callable,
automatic `PluginEntry` attachment, and the
`plugin.<manifest.id>.` cache-id sandbox. Working decisions
behind these surfaces are recorded in
[ADR-7 § "Slice 6"](../adr/7-v0.1.0-slice-decisions.md); when
this document disagrees with the ADR, the ADR binds.

## Why this exists

Rigor's persistent cache (ADR-6, v0.0.8 / v0.0.9) is a single
sharded directory of binary entries keyed by
`(producer_id, params, descriptor)`. Slice 6 extends the
producer side of that contract to plugin authors so that
plugin contributions whose computation is expensive
(parsing schemas, building dynamic-member tables, indexing
generated metadata) cache across `rigor check` runs and
invalidate correctly when their inputs change.

ADR-7 § "Slice 6" pins three implementation choices:

- **6-A.** A DSL declaration (`Plugin::Base.producer`) plus an
  imperative helper (`Plugin::Base#cache_for`) hybrid. The
  declaration carries the id and serialiser pair; the helper
  performs the round-trip so plugin authors do not have to
  construct a `Cache::Descriptor` by hand.
- **6-B.** The loader / Services helper auto-attaches a
  per-plugin `PluginEntry` template (id, version,
  config_hash) to every `cache_for` round-trip. Plugin id +
  version + config invariants are enforced by construction.
- **6-C.** Plugin-declared producer ids are auto-prefixed
  `plugin.<manifest.id>.` so plugin caches stay sandboxed
  from built-in producers (`rbs.*` etc.) and from each
  other.

## Public surface (drift-pinned)

### `Rigor::Plugin::Base.producer(id, watch: nil, serialize: nil, deserialize: nil, generation_cap: :unbounded, &block)`

Class-level DSL that registers a producer. The block is the
producer body; it runs through `instance_exec` so `self`
inside the block is the plugin instance — `io_boundary`,
`services`, `manifest`, `config` are all in scope. The block
receives the call-site `params` Hash as its sole argument;
`params` mixes into the cache key per
`Cache::Descriptor#cache_key_for` (v0.0.8).

The block MUST return everything it produces in its value. A
cache hit skips the block, and with it any side effect the
block would have had: an instance variable it set, a
disclosure it registered. Anything the plugin needs again on a
warm run (parse errors to disclose, for one) rides in the
returned value ([#1954](https://github.com/rigortype/rigor/issues/1954)).

`watch:` (ADR-60 WD3) declares the glob coverage of a
discovery-style producer — the directories whose file
*additions* / *removals* must invalidate the cached value even
when the producer block read its inputs by globbing (so an
in-block read can't see a file that wasn't there). It is either
a static `Array` of `[roots, pattern, …]` tuples (`roots` a
`String` or `Array<String>`; one or more glob-pattern suffixes
per tuple), or a `Proc` run through `instance_exec` on the
plugin instance at `cache_for` time (NOT at class-definition
time — search roots are typically computed in `#init` from
config) returning that Array. Each evaluated `(root, pattern)`
becomes a `Cache::Descriptor::GlobEntry` row in the producer's
dependency descriptor — one entry digests the whole glob, so a
content change, an addition, or a removal all invalidate. Plugin
rows are always the default `:stat` mode: a `watch:` declares the
inputs a producer reads, so its rows must carry their content.
The narrower `:names` mode ([`cache.md`](cache.md) §
"Slot entries", #979) is for a listing whose files are separately
covered, and no plugin row qualifies.

`generation_cap:` declares how many generations of this
producer's entries survive `Cache::Store#evict!`'s compaction
pass (see [`cache.md`](cache.md) § "Compaction"). The default,
`Cache::Store::UNBOUNDED_GENERATIONS`, suits the usual plugin
producer — keyed per file or per discovered unit, with many
entries live at once — and leaves it to the size-based LRU pass
alone. A producer whose entries are whole-project and
content-keyed (each run orphans the previous entry) declares a
small positive `Integer` instead. Any other value raises
`ArgumentError` at class-definition time, so a whole-project
plugin producer cannot end up silently uncapped.

`serialize:` / `deserialize:` apply to the producer's return
**value** (the cache layer wraps them around the stored
`[value, dependency_descriptor]` pair). Default round-trip is
`Marshal.dump` / `Marshal.load` per the v0.0.9 callable
surface; producers whose return values are not Marshal-clean
(RBS-native objects with `RBS::Location` members, raw `IO`,
…) MUST supply their own pair.

`Plugin::Base.producers` returns a frozen `{ id => entry }`
snapshot. Inherited producers from a superclass are NOT
surfaced — the loader instantiates one subclass per
registration and producer tables stay flat.

### `Rigor::Plugin::Base#io_boundary`

Memoised per-plugin `Rigor::Plugin::IoBoundary` (slice 2). The
boundary's accumulated entries feed cache invalidation for
`cache_for` round-trips: under ADR-60 WD3 record-and-validate the
boundary snapshot is taken **after** the producer block runs, so
every read the block performs (including reads it discovers
mid-computation) is captured — there is no "read before
`cache_for`" ordering requirement. `#read_file(path)` records a
`:stat` `FileEntry` — or, when the path does not exist, an absence
row (`FileEntry.absent`, ADR-45 WD1 / #577) that reads stale once the
file appears; `#file?(path)` / `#directory?(path)` record the same
existence dependency for a probe the producer never read
(`FileEntry.present` / `FileEntry.absent`, WD1b / #613) — a producer
that gates its work on `File.file?` instead records nothing and is
served past the file's appearance; `#list_directory(path)` records a
`GlobEntry` over `path/*` (ADR-45 WD1c / #629) — the listing
fingerprint for a producer that answers "which of these candidate
files exists here?", one row per consulted directory instead of one
per candidate path, and stale on any addition, removal or edit under
it; `#list_directory_kinds(path)` records a `:kinds` `GlobEntry` over
`path/*` that reads stale when an entry appears, vanishes or changes kind
(#1959). Those `GlobEntry` rows join the producer's evaluated `watch:`
globs in the dependency descriptor; `#open_url(url)` records a `ConfigEntry`
keyed `"url:#{url}"` whose `value_hash` is the response body's
SHA-256. A `ConfigEntry` (URL read) in the dependency descriptor
makes the entry never-fresh — a producer that fetched a URL
recomputes every run, which is sound (a remote document has no
cheap local re-validation). See "Invalidation contract" below.

`Plugin::Base#glob_descriptor(roots, *patterns)` became **private**
in ADR-60 WD3 (it is the building block `watch:` is implemented on);
plugin code declares `watch:` instead of composing descriptors by
hand.

### `Rigor::Plugin::Base#cache_for(producer_id, params: {}, descriptor: nil)`

Returns a callable that performs the cache round-trip for the
named producer through `Cache::Store#fetch_or_validate` (the
ADR-45 record-and-validate path). The callable, when called,
returns the cached value when the recorded dependencies are
still fresh, or runs the producer block and records a fresh
entry otherwise.

Whichever way the value arrives, the plugin's `io_boundary` then
holds every row of the producer's dependency descriptor
([#1558](https://github.com/rigortype/rigor/issues/1558)). A hit
runs no block, so the served entry's stored rows are replayed into
the boundary (`IoBoundary#replay`, handed the rows by
`fetch_or_validate`'s `on_hit:`). A miss read its inputs itself,
and replaying the descriptor it just recorded adds the evaluated
`watch:` rows, the only rows its block did not record. The
boundary is per plugin instance and accumulates for the run, so
the rows reach:

- the ADR-45 run-result descriptor, which folds in every plugin
  boundary after the run (see [`cache.md`](cache.md) § "The
  run-descriptor row inventory"); and
- the dependency descriptor of every producer on the same instance
  computed afterwards: one whose block asked this producer, and one
  that composes a value this producer returned earlier in the run.

Without the replay a served producer's inputs dropped out of both,
and each validated fresh after those inputs changed.
rigor-activerecord's `:model_index`, recomputed after a model edit
while `:schema_table` was served, kept its old columns across a
later `db/schema.rb` edit in the run slot, under `--workers` and
under `--incremental`, until `--no-cache`.

The replayed rows are the ones the hit just validated against the
filesystem, and they merge by the boundary's own precedence (see
[`plugin-trust.md`](plugin-trust.md) § `IoBoundary`): no row is
duplicated, and none the boundary already holds is weakened. No
cache key moves, because a boundary descriptor is validation-only
and the replay does not change what a producer's key is built from.
An entry written before #1558 lacks the replayed rows, so
`Descriptor::SCHEMA_VERSION` went to 11 and every such entry misses
once (see [`cache.md`](cache.md) § "The run-descriptor row inventory"
for the one install layout the engine identity alone left exposed).

When `services.cache_store` is `nil` (e.g. CLI `--no-cache`),
the callable bypasses the cache and runs the producer block
every time — same semantics as the v0.0.9 cache surface for
built-in producers.

Producer ids are auto-prefixed `plugin.<manifest.id>.`; the
cache-store layout for a producer registered as `:schema_table`
on a plugin with `manifest.id = "rails"` lives at
`<root>/plugin.rails.schema_table/<2-prefix>/<62-suffix>.entry`.

The optional `descriptor:` kwarg supplies extra
`Cache::Descriptor` rows for **identity** inputs that belong in
the cache *key* — typically gem-version `GemEntry` pins or
`ConfigEntry` rows for external state the `IoBoundary` cannot
capture itself. The passed descriptor flows through
`Cache::Descriptor.compose` with the auto-built `PluginEntry`
template; per-slot conflicts raise `Cache::Descriptor::Conflict`
so divergent inputs surface rather than silently shadowing. The
`IoBoundary` read history does NOT enter the key — it is recorded
post-compute into the dependency descriptor.

## Cache descriptor composition (6-B)

`Plugin::Base#cache_for` keys the entry on the stable identity
inputs and records the read dependencies separately:

- **Key descriptor** — the plugin's **`PluginEntry` template**
  `(id, version, config_hash)` (where `config_hash` is the
  SHA-256 of the canonicalised plugin config — sorted keys,
  recursive Symbol → String — so two instances with different
  `config:` land in different slices), composed with the
  `engine-source` row (see [`cache.md`](cache.md)), with a
  `project-parse` row for the Prism version and `target_ruby`
  the plugin's own parses read
  ([#4123](https://github.com/rigortype/rigor/issues/4123)), with the
  optional `descriptor:` identity extras, plus the user's
  **`params:`** hash (mixed through `Descriptor#cache_key_for`).
- **Dependency descriptor** (recorded after the block runs, then
  re-validated by re-digest on the next run via
  `Descriptor#fresh?`) — the `IoBoundary`'s post-compute
  `FileEntry` / `ConfigEntry` / `GlobEntry` rows plus the evaluated
  `watch:` `GlobEntry` rows. The boundary holds everything the
  plugin instance observed so far in the run, so this includes the
  rows of any producer asked earlier, whether computed or served
  (#1558, above). ADR-60 WD3 accepts that over-approximation: it
  can cost a spurious recompute, never a stale hit.

Plugin authors do not construct descriptors manually: in-block
reads are captured automatically, and `watch:` declares glob
coverage.

## Invalidation contract

Under ADR-60 WD3 the dependency descriptor is recorded **after**
the producer block runs, so a producer reads its inputs inside
the block and `watch:` covers a directory glob's additions /
removals:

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

The producer's in-block `read_file` records a `:stat`
`FileEntry` into the dependency descriptor; if the file changes
between runs, the recorded digest no longer matches, the entry
is not fresh, and `cache_for` recomputes. A `read_file` that
raises because the path is missing records an absence row instead
(ADR-45 WD1, #577), so a producer that took a fallback on a missing
file — a `:schema_table` that rescued `Errno::ENOENT` — recomputes
once the file appears. A `watch:` glob digests
every matching file, so adding or removing a file under the glob
also invalidates. `producer_value(id, params:)` (ADR-60 WD4)
runs the round-trip with a nil-inclusive memo and a
`StandardError` rescue (`producer_error(id)` surfaces the failure);
a plugin that needs distinct per-failure messages keeps a bespoke
`rescue` ladder around `cache_for(id).call`.

**Every project file a plugin reads, lists or probes MUST reach a
row**: through the boundary (`#read_file`, `#file?`,
`#directory?`, `#list_directory`, `#list_directory_kinds`, `#glob`) or, for the reads of a
producer block, through a `watch:` glob covering the file. A plain
`File.read`, `Dir.glob` or `Prism.parse_file` records nothing, in
`#prepare` as much as in a producer block. The run-result caches
answer a run whose analysed files are unchanged without loading the
plugin, and a producer entry with no row is served after any edit.
`rigor-ffi`'s `:ffi_catalog` declared no `watch:` and parsed every
`.rb` with `Prism.parse_file`, so it kept its first catalog across
edits to analysed files too. Its walk now lists the project root with
`#list_directory_kinds` and globs `**/*.rb` under each real top-level
directory other than `vendor/`, so neither a warm validation nor a
`bundle install` into an in-tree `vendor/bundle` walks that tree
([#1959](https://github.com/rigortype/rigor/issues/1959)); the listing
row carries each entry's kind because the walk descends a real
directory and not a symlinked one, so a top-level `gen` that changes
kind under the same name changes what it reads. It reads only regular
files, and a symlink only where it resolves to one: a directory named
`*.rb` is walked and not read, and a fifo, socket or device is not read at
all ([#2113](https://github.com/rigortype/rigor/issues/2113)). Known gap: a path that exists but is not a regular file (a fifo, a socket, a
directory named `*.rb`, or a symlink to one of these) records no existence row,
because `#file?` records nothing for a present non-file. A nested match is covered
only by the `:names` row, a name-only membership fingerprint, so a nested fifo or
empty directory that later becomes a regular file under the same name leaves the
walk fresh, and a warm run keeps serving the catalog without that file's
declarations. A top-level entry that changes kind is caught by the `:kinds` row,
but a top-level symlink whose target changes kind is not. Follow-up issue to be filed. `rigor-dry-schema`,
`rigor-dry-validation` and `rigor-graphql` listed their `paths:`
directories with `Dir.glob`, so a new file that `exclude:` keeps
out of analysis, and which they scan all the same, reached no cache
([#1803](https://github.com/rigortype/rigor/issues/1803)).
`rigor-actionpack`'s render-locals index listed `app/helpers` and
the `view_search_paths:` roots the same way, so a helper, or a
template under a root its template globs do not claim, reached no
cache either. Its view-assigns walk and `rigor-activejob`'s
`config/environments` listing list through `#glob` too, although
another row already covered each: the `:controller_index` `watch:`
glob, and `Effects::PluginFacts#digest`, which carries the queue
adapter. A row that happens to cover a listing is not the listing's
own row. A
membership-only `#glob` row needs a `#read_file` of each match the
answer depends on. `spec/docs/plugin_io_boundary_spec.rb` is a
lexical check of the common spellings (`File.read`, `Dir.glob`,
`Pathname(...).read`, `open(`, `YAML.load_file`, …) in `plugins/*/lib`,
not a proof: it does not see a receiver held in a variable, a
`send`, or a read inside a library the plugin calls. It lists each
call it finds with the reason it needs no row, or as a known gap
that needs one, and fails on a new one.

A producer that consumes another producer of the same plugin
declares nothing extra. Asked inside its block, or earlier in the
run, the consumed producer leaves its rows in the boundary whether
it was computed or served (#1558), so the consumer's entry goes
stale when the consumed producer's inputs change.

**A producer that reads another plugin's fact MUST key on that fact
through `descriptor:`.** A fact published into `services.fact_store`
carries no dependency rows: its inputs were read through the
publishing plugin's boundary, not the consumer's, so the consumer's
entry records nothing that moves when they change. A producer whose
block composes `read_fact(plugin_id: …, name: …)` therefore keeps
serving the old fact after the publisher's input is edited, in the
run slot and under `--incremental` alike, until `--no-cache`. Pass a
`ConfigEntry` whose `value_hash` digests the fact's value in
`descriptor:`, so a changed fact is a different key and a miss.
`producer_value` takes no `descriptor:`, so such a consumer calls
`cache_for` itself:

```ruby
table = read_fact(plugin_id: "schema-source", name: :schema_table)
fact_row = Rigor::Cache::Descriptor::ConfigEntry.new(
  key: "fact:schema-source:schema_table",
  value_hash: Digest::SHA256.hexdigest(Marshal.dump(table))
)
cache_for(:model_index, descriptor: Rigor::Cache::Descriptor.new(configs: [fact_row])).call
```

No bundled producer reads a fact inside its block; the bundled
plugins read facts in `#prepare` or per file, outside any producer.

Identity inputs (gem versions, sibling-plugin config, external
state the boundary can't read) compose into the **key** via the
`descriptor:` kwarg; a key change is a cache miss.

### `Rigor::Plugin::Base#incremental_state_fingerprint` — the `--incremental` fact surface ([ADR-88](../adr/88-incremental-plugin-fact-soundness.md))

The `--incremental` snapshot's `plugin_fact_digest` (see
[`cache.md` § IncrementalSnapshot](cache.md#plugin_fact_digest--plugin-fact-soundness-adr-88))
must cover every cross-file value a cached diagnostic can depend on, or a
plugin edit could leave a consumer stale. Two channels are automatic — every
ADR-9 fact-store publication and every `producer` value are digested without
plugin cooperation. This **optional** hook is the third channel, for a
plugin whose `dynamic_return` / `narrowing_facts` contributions read from an
internal catalog that is neither a fact-store publication nor a `producer`
value:

```ruby
class MyPlugin < Rigor::Plugin::Base
  # Return a stable, Marshal-clean value that CHANGES exactly when this
  # plugin's cross-file contribution surface changes, and is STABLE across
  # runs when it does not.
  def incremental_state_fingerprint
    catalog_digest   # e.g. a SHA-256 over the plugin's parsed sig catalog
  end
end
```

Contract:

- The hook is **optional** — a plugin that defines it is consulted (via
  `respond_to?`), one that does not is not. There is no default on
  `Plugin::Base`.
- A plugin whose contributions derive **only** from each analysed file's own
  content (already re-analysed when that file changes) has no *own* cross-file
  surface. It should still define the hook returning a **stable sentinel
  string** (e.g. `"per-file-lets"`) — this positively declares "no cross-file
  fact surface", keeping the plugin incremental-capable. Bundled `rigor-rspec`,
  `rigor-minitest`, `rigor-mangrove`, `rigor-railties`, and
  `rigor-activesupport-core-ext` do exactly this. `rigor-ffi` returns its
  detected `:ffx` / `:ffi` target instead, because that target is read from
  `./Gemfile.lock` and `ext/**/extconf.rb`, which no analysed file's content covers.
- The hook covers the `--incremental` snapshot only. The run-result caches —
  the `--incremental` slot and the plain `rigor check` entry — answer an
  unchanged run without loading the plugin, so they never call the hook: they
  see the state behind it only through the rows the plugin's `IoBoundary`
  recorded. A hook whose value depends on project files MUST therefore read
  them through the boundary (`#read_file`, `#file?`, `#glob`, …), or a change
  to one with no source edit is served the previous answer. `#glob` records
  only which files match; a hook that depends on a match's content must
  `#read_file` that match. `rigor-ffi` reads
  its target's inputs that way ([#1652](https://github.com/rigortype/rigor/issues/1652)).
- A plugin that registers `dynamic_return` / `narrowing_facts` contributions
  and provides **none** of the three channels makes the snapshot un-reusable
  for the run and is named in the run output — incremental degrades to a full
  analysis rather than risk a stale reuse.
- All three channels are digested by value (`Cache::ValueDigest`,
  [#1574](https://github.com/rigortype/rigor/issues/1574)): equal values digest
  alike however they share objects, so a producer value served from the cache
  digests as it did when computed. A value the digest cannot read — a Proc, an
  IO, a Hash with a default proc, an instance of an anonymous class, a cyclic
  structure — makes the plugin opaque. The `--incremental` note states that
  reason: it names the producer, fact or hook and the class of the value, so the
  author knows what to change (a raising hook is named by its exception class).
  Keep a
  contribution's state where the digest reads it: plain values, Data, Struct,
  exceptions (message, backtrace, cause) and instance variables, not instance
  variables set on a String, Array or Hash or modules `extend`ed onto an object.
- `--verify-incremental` is the standing backstop: a hook that fails to move
  when the plugin's real contribution moved surfaces there as a byte
  mismatch.

## Cache-id sandbox (6-C)

`Plugin::Base#cache_for` rewrites the producer id to
`plugin.<manifest.id>.<id>` so plugin authors cannot collide
with built-in producers (which use unprefixed `rbs.*` ids
today) or with each other (every plugin's ids live under their
own manifest id namespace). The prefix lives within the
existing `Cache::Store::VALID_PRODUCER_ID = /\A[a-z][a-z0-9._-]*\z/`
regex; on-disk attribution is unambiguous through
`rigor check --cache-stats`.

## What slice 6 deliberately does NOT do

- **Re-attempt the v0.0.9 per-method `Reflection` cache
  carry-over.** Per ADR-7 § "Slice 6-D", that work is
  descoped and lands in a separate v0.1.x ticket so the
  engine-internal regression investigation does not entangle
  with the new public plugin API.
- **Cross-machine cache sharing.** Per ADR-6 the cache is
  single-machine; plugin-side producers inherit that
  constraint.
- **LRU eviction / size cap.** *(Superseded by ADR-54.)* As
  of slice 6 plugin caches shared the unbounded ADR-6 layout;
  ADR-54 WD3 gave the shared `Cache::Store` a `cache.max_bytes`
  default of 256 MB and an LRU `#evict!` pass that runs after
  every check. Plugin-side producer entries live in that same
  Store and are reaped by mtime exactly like the built-in
  `rbs.*` entries — they are no longer unbounded. Set
  `cache.max_bytes: null` to restore the unbounded layout, or
  run `--clear-cache` to purge.
