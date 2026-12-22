# Opt-in Dependency-Source Inference

Status: **Stable (shipped in v0.1.4, with slice 5 extensions).** The binding design is [ADR-10](../adr/10-dependency-source-inference.md); when this spec disagrees with ADR-10, the ADR binds.

## Scope

Rigor's default inference boundary is RBS: methods on a class without a signature (RBS / RBS::Inline / generated stub / plugin contract) resolve to `Dynamic[top]`. Gems opted into via `.rigor.yml`'s `dependencies.source_inference:` have their Ruby source walked by the engine, with inferences crossing the gem boundary wrapped in `Dynamic[T]`. The opt-in is per gem and orthogonal to `paths:` and `signature_paths:` / `libraries:`.

## Configuration

```yaml
# .rigor.yml
paths:
  - lib

dependencies:
  source_inference:
    - gem: rack
      mode: when_missing
    - gem: faraday
      mode: when_missing
      roots: [lib]
    - gem: legacy-noop-gem
      mode: disabled
```

Parsed by [`Rigor::Configuration::Dependencies`](../../lib/rigor/configuration/dependencies.rb) and mirrored in [`schemas/rigor-config.schema.json`](../../schemas/rigor-config.schema.json).

| Field | Type | Required | Default | Notes |
| --- | --- | --- | --- | --- |
| `gem` | non-empty `String` | yes | — | Bundle-resolvable gem name. |
| `mode` | enum | no | `when_missing` | `disabled`, `when_missing`, or `full`. |
| `roots` | `Array<String>` | no | `["lib"]` | Per-gem subdirectories the walker MAY visit. |
| `dependencies.budget_per_gem` | `Integer` | no | `5000` | Per-gem method-definition cap (`1250..20000`). Hitting the cap stops harvesting and emits `dynamic.dependency-source.budget-exceeded`. |
| `dependencies.budget_overrun_strategy` | enum | no | `:walker_cap` | `:walker_cap` (α) or `dependency_silence` (β). |

### Modes

| Mode | Behaviour |
| --- | --- |
| `disabled` | Skipped by `Builder` before resolution; contributes nothing and emits no missing-gem diagnostic. |
| `when_missing` | Walk gem source only when no signature contract exists for `(class_name, method_name)`. RBS / RBS::Inline / stubs / plugins always win. **Recommended default.** |
| `full` | Always walk gem source even when RBS is present. RBS still wins on dispatch, and overlaps emit `dynamic.dependency-source.boundary-cross`. |

### Hard exclusions

Even when listed, the walker MUST skip:

- **C extensions and non-Ruby files:** only `.rb` files are loaded.
- **Top-level `spec/` / `test/` / `bin/` roots:** filtered before walking by `DependencySourceInference::Walker::HARD_EXCLUDED_ROOTS` (nested `spec/`/`test/` under `lib/` are kept).
- **Files outside `roots:`:** default `["lib"]`; never overridden upward by config.

## Public-API drift surface

Locked by [`spec/rigor/public_api_drift_spec.rb`](../../spec/rigor/public_api_drift_spec.rb); signature changes must update `PublicApiDriftSnapshots::*` in the same commit.

| Surface | Module | Slice |
| --- | --- | --- |
| `Rigor::Configuration#dependencies` | Configuration | Slice 1 |
| `Rigor::Configuration::Dependencies` value object | Configuration | Slice 1 |
| `Rigor::Configuration::Dependencies::Entry` Data shape | Configuration | Slice 1 |
| `Rigor::Configuration::Dependencies::DEFAULT_BUDGET_PER_GEM` / `MIN_BUDGET_PER_GEM` / `MAX_BUDGET_PER_GEM` | Configuration | Slice 4 |
| `Rigor::Configuration::Dependencies#budget_per_gem` | Configuration | Slice 4 |
| `Rigor::Analysis::DependencySourceInference` namespace | Analysis | Slice 2a |
| `Rigor::Analysis::DependencySourceInference::GemResolver.resolve` | Analysis | Slice 2a |
| `Rigor::Analysis::DependencySourceInference::Index` | Analysis | Slice 2a / 2b-i |
| `Rigor::Analysis::DependencySourceInference::Index#budget_exceeded` | Analysis | Slice 4 |
| `Rigor::Analysis::DependencySourceInference::Builder.build` | Analysis | Slice 2a |
| `Rigor::Analysis::DependencySourceInference::Walker.walk(budget:)` | Analysis | Slice 2b-i / 4 |
| `Rigor::Analysis::DependencySourceInference::Walker::Outcome` Data shape | Analysis | Slice 4 / #1672 (`refinements`) / #1814 (`bound`) |
| `Rigor::Analysis::DependencySourceInference::Index#refinements` | Analysis | #1672 |
| `Rigor::Analysis::DependencySourceInference::Index#bound_constant?` | Analysis | #1814 |
| `Rigor::Analysis::DependencySourceInference::GemResolver.dependency_entries` / `Resolved#dependency_entry` | Analysis | #1814 |
| `Rigor::Environment#dependency_source_index` | Environment | Slice 2b-ii |
| `Rigor::Cache::Descriptor::DependencyEntry` | Cache | Slice 3 |
| `Rigor::Cache::Descriptor#dependencies` slot | Cache | Slice 3 |
| `Rigor::Analysis::DependencySourceInference::Index#cache_descriptor` | Analysis | Slice 3 |

## Resolution and indexing

`Analysis::Runner#run` builds a per-run `DependencySourceInference::Index` once at run start (after plugin loading, before per-file iteration):

```text
Configuration::Dependencies -> Builder.build(dependencies)
                                 ├─ GemResolver.resolve(entry)
                                 ├─ Walker.walk(resolved, budget:)
                                 └─ returns frozen Index
```

`GemResolver.resolve(entry)` checks `Gem.loaded_specs[name]` first, then `Gem::Specification.find_by_name(name)`:

| Outcome | Meaning |
| --- | --- |
| `Resolved(gem_name:, version:, gem_dir:, mode:, roots:)` | Spec located; `version` is a `String` for cache-descriptor round-tripping. |
| `Unresolvable(gem_name:, reason: :not_in_bundle)` | Spec absent. Runner emits `dynamic.dependency-source.gem-not-found` (`:warning`); gem contributes nothing. |

`Builder.build` skips `mode: :disabled` entries before resolution, walks `Resolved` entries, and surfaces `Unresolvable` entries.

`Index` readers (`Index::EMPTY` is the frozen empty singleton):

- `#resolved_gems` / `#unresolvable` — `Array`s of `Resolved` / `Unresolvable`.
- `#method_catalog` — frozen `Hash{[class_name, method_name] => :instance | :singleton}`.
- `#contribution_for(class_name:, method_name:)` — recorded kind or `nil`.
- `#refinements` — frozen `Hash{refined_class => Hash{method_name => Array<refining_module>}}` (#1672).
- `#bound_constant?(segment)` — `true` if a walked gem binds a constant matching `segment` (or its last segment under an unspellable owner) without declaring a class/module (#1814).
- `#mode_for(class_name)` / `#full_mode?(class_name)` — chains `class_to_gem` → `gem_modes`.
- `#budget_exceeded` — frozen `Array<String>` of gem names that hit `budget_per_gem`.
- `#empty?` — `true` when no resolved gems were registered.
- `#cache_descriptor` — frozen [`Cache::Descriptor`](cache.md) with one `DependencyEntry` per resolved gem.

## Walker

`DependencySourceInference::Walker.walk(gem_dir:, roots:, budget:)` parses `*.rb` files under accepted roots without an `Inference::Scope`.

Recognition rules:

- `class Foo` / `module Bar` push onto the qualified-name prefix and recurse.
- `class << self` (only; `class << expr` is opaque) pushes the singleton-scope flag.
- `def foo` records `(Class, :foo, :instance)` (or `:singleton` under `class << self`).
- `def self.foo` records `(Class, :foo, :singleton)` regardless of surrounding flag.
- Per-class first-write wins when identical names appear with different kinds.
- `refine X do ... end` is walked as a refine body, not part of the enclosing module.
- Constant writes without class/module declarations are collected for `Outcome#bound` / `#bound_segments`.

Per-file errors (files Prism cannot parse, `Prism.parse_file` exceptions, files outside `roots:`) silently degrade to no contribution from that file so third-party code never pollutes user diagnostics.

### Refine bodies (#1672, #1814)

- **Recognition:** matches `Inference::ScopeIndexer.module_refine_target` (implicit- or `self`-receiver `refine` with one constant arg and a literal block, where `self` is not known to be a class). Inside `class`, `class << ...`, `Class.new`, `Struct.new`, or `Data.define`, `refine` walks as an ordinary call (#1689). Instance `def`s inside a `refine` body MUST NOT enter `#method_catalog`; nested `class`/`module` declarations still walk under the lexical prefix.
- **Table construction:** `Walker.walk` delegates each file to `Inference::ScopeIndexer.refinement_table` and unions per-file tables (parity pinned by `walker_walk_census_parity_spec.rb`). Computed targets record under the wildcard class, incomplete bodies record names-wildcard rows, `refine` inside a method or a `:refine` literal records a targets-wildcard row (ADR-121 WD7), and top-level `refine` records under `""`. A `:refine` literal the census cannot attribute leaves `"*"` (making every module opaque, #1829).
- **Constant-bound targets (#1814):** `Walker` collects constant writes (assignments, operator/multiple assignments, rooted path writes) that do not declare a class or module (per `DeclarationWalk::Rules.meta_new_rvalue`).
  - `Outcome#bound` holds lexically resolved names under enclosing `class`/`module` headers (including all compact-header readings); `#bound_segments` holds the last segment for unspellable owners (non-rooted path writes, `self::K =` in a block, writes under `class << ...`, literal `const_set` not creating a class).
  - `Index#bound_constant?` unions both across walked gems. At read time, `InEffectRefinements.class_wildcard_key?` (ADR-121 WD7) treats a class-unknown key as wildcard when any segment is bound by the project census or any prefix (dropping leading `Object::`) is bound by a walked gem. Matching by bound name rather than last segment prevents gem constants like `RBS::BuiltinNames`'s `String` from widening unrelated project spellings like `Ext::String`.
- **Integration & bounds:** `Builder` unions gem tables into `Index#refinements`, which the runner unions into `discovered_refinements`. Files skipped after hitting `budget_per_gem` contribute no rows or bound constants. Per ADR-121 WD3, gem refine bodies are not inferred: refined calls into them type as `Dynamic[top]`.

## Dispatcher tier

`Inference::MethodDispatcher.dispatch` consults `DependencySource.try_dispatch` strictly below RBS and plugin contracts, and above `UserClassFallback`:

```text
constant-folding / shape / kernel / iterator / block-folding tiers
RbsDispatch.try_dispatch                              ── RBS / RBS::Inline / stub / plugin
                                                         ↓ (no contract)
DependencySource.try_dispatch                         ── ADR-10 (this tier)
                                                         ↓ (no entry)
UserClassFallback.try_dispatch                        ── Kernel / Module intrinsics
                                                         ↓
call.undefined-method                                 ── final
```

- **Receiver veto:** plugins declare `manifest(owns_receivers: ["ActiveRecord::Base"])` to claim sole ownership of a class and its subclasses (`Environment#class_ordering`); owned receivers decline before consulting the gem catalog.
- **Return type:** returns `Dynamic[top]` (`Type::Combinator.untyped`) when a `Type::Nominal` / `Type::Singleton` receiver's `(class_name, method_name)` matches the catalog.
- **`mode: :full` overlap:** when RBS resolves to a non-`Dynamic[top]` carrier and a `mode: :full` gem catalog also contains `(class_name, method_name)`, RBS wins on dispatch and the dispatcher records an advisory `dynamic.dependency-source.boundary-cross` event on `Environment#boundary_cross_reporter`.

## Budget enforcement

Each opt-in gem gets an independent `budget_per_gem` pool (unit: harvested method definitions; default `5000`, range `1250..20000`).

- **Walker cap (α semantics, default `:walker_cap`):** on reaching `budget`, `Walker.walk` stops harvesting the current file and skips remaining files/roots, returning `Outcome.new(catalog: ..., truncated: true)`. Harvested methods resolve to `Dynamic[top]`; unharvested methods fall through to `UserClassFallback`.
- **Dependency silence (β semantics, `budget_overrun_strategy: dependency_silence`):** on catalog miss, if `Index#class_to_gem` maps the receiver class to a budget-exceeded gem, the dispatcher returns `Dynamic[top]` instead of falling through.
- **Diagnostic emission:** `Runner` consumes `Index#budget_exceeded` once per run via `#dependency_source_budget_diagnostics`, emitting one `dynamic.dependency-source.budget-exceeded` `:warning` per exceeded gem.

## Cache slice

[`Rigor::Cache::Descriptor`](cache.md) (`SCHEMA_VERSION` 2) carries a `dependencies:` slot of `DependencyEntry` rows:

| Field | Type | Notes |
| --- | --- | --- |
| `gem_name` | `String` | Declared gem name. |
| `gem_version` | `String` | `Resolved.version` as `String`. |
| `mode` | `:disabled` / `:when_missing` / `:full` | Mirrors `Configuration::Dependencies::VALID_MODES`. |

- `Cache::Descriptor.compose` groups by `gem_name` and raises `Conflict` if contributors disagree on `gem_version` or `mode`.
- `Index#cache_descriptor` lifts `Resolved` entries into `DependencyEntry` rows (`Unresolvable` and `disabled` entries are excluded).
- `GemResolver.dependency_entries(dependencies)` lifts non-disabled resolved entries without walking the gem; `Analysis::RunCacheKey.descriptor` carries them in `dependencies:` and `IncrementalSnapshot.fingerprint` hashes them as a `dependency-source` part (#1814). Editing a gem's files without changing its version is not detected by the cache.

## Diagnostic family

Every rule uses the `dynamic.dependency-source.*` prefix ([`diagnostic-policy.md`](../type-specification/diagnostic-policy.md)):

| Rule | Severity | Status | Meaning |
| --- | --- | --- | --- |
| `dynamic.dependency-source.gem-not-found` | `:warning` | Live | Listed gem not resolvable via RubyGems; gem contributes nothing. |
| `dynamic.dependency-source.budget-exceeded` | `:warning` | Live | Per-gem `budget_per_gem` tripped; emitted at most once per gem per run. |
| `dynamic.dependency-source.boundary-cross` | `:info` | Live | RBS (non-`Dynamic[top]`) and a `mode: :full` gem catalog both define `(class_name, method_name)`. RBS wins; deduped per `(class_name, method_name, gem_name)`. |
| `dynamic.dependency-source.config-conflict` | `:warning` | Live | `.rigor.yml` `includes:` chain produced conflicting `mode:` entries for the same gem; later entry wins, `roots:` unioned, deduped per `(gem, prior-mode, new-mode)`. |

## Boundary contracts

- **ADR-2 (read-only trust):** `source_inference` is read-only. Rigor parses `.rb` files under `roots:` and never loads or executes gem code; network access stays disabled.
- **ADR-5 (Robustness Principle):** gem-inferred returns are wrapped in `Dynamic[T]` so accidental narrow inferences never leak as authored contracts; RBS erasure ([`rbs-erasure.md`](../type-specification/rbs-erasure.md)) exports `Dynamic[T]` as `untyped`.
- **ADR-9 (plugins):** plugins sit strictly above the dependency-source tier and can veto gem-source inference per receiver hierarchy via `manifest(owns_receivers:)`.

## Deferred follow-ups

Tracked on [ADR-10](../adr/10-dependency-source-inference.md) § "Open questions":

- **Cache size cap (`dependencies.cache_size`):** deferred until cache growth warrants a global cap.
- **Configurable dispatcher tier ordering:** allowing gem source to override plugin output in narrow cases; deferred until requested.
