# Opt-in Dependency-Source Inference

Status: **Stable.** Specifies opt-in gem-source walking (`dependencies.source_inference:`, [ADR-10](../adr/10-dependency-source-inference.md); ADR-10 binds on conflict).

## Scope and Configuration

By default, un-signatured gem methods resolve to `Dynamic[top]`. Gems listed in `.rigor.yml` under `dependencies.source_inference:` have their `.rb` sources walked (read-only; never executed), with inferences crossing the gem boundary wrapped in `Dynamic[T]` ([ADR-5](../adr/5-robustness-principle.md)).

| Key | Type | Default | Semantics |
| --- | --- | --- | --- |
| `gem` | non-empty `String` | required | Bundle-resolvable gem name. |
| `mode` | `:disabled \| :when_missing \| :full` | `when_missing` | `disabled`: skipped; `when_missing`: walk only when no signature/plugin contract exists; `full`: walk even with RBS present (RBS wins; overlaps emit `dynamic.dependency-source.boundary-cross`). |
| `roots` | `Array<String>` | `["lib"]` | Per-gem subdirectories permitted; files outside `roots:` are never visited. |
| `dependencies.budget_per_gem` | `Integer` (`1250..20000`) | `5000` | Per-gem method-definition harvest cap. |
| `dependencies.budget_overrun_strategy` | `:walker_cap \| :dependency_silence` | `:walker_cap` | `:walker_cap` stops harvesting and falls through to lower tiers; `:dependency_silence` returns `Dynamic[top]` for unharvested methods on classes mapped to the exceeded gem. |

**Hard exclusions:** The walker MUST skip non-`.rb` files, C extensions, top-level `spec/` / `test/` / `bin/` directories, and files outside `roots:`. Unparseable gem files fail soft (contribute nothing) without polluting project diagnostics.

## Indexing, Refinements, and Dispatch Tier

- **Resolution (`GemResolver` / `Builder` / `Index`):** Locates non-disabled gems via loaded/Bundler specs (`Resolved` vs `Unresolvable` emitting `dynamic.dependency-source.gem-not-found`). Walks `class`/`module`/`class << self`/`def`/`def self.` and constant writes; unrecognised/missing files degrade silently.
- **Refinements:** `refine X do ... end` bodies inside walked gems populate `Index#refinements` (with wildcard keys for computed targets or unspellable `const_set`/non-class constants), never `#method_catalog`; gem refine calls type as `Dynamic[top]` (ADR-121).
- **Dispatcher tier:** `DependencySource.try_dispatch` sits strictly below RBS and plugin contracts, and above `UserClassFallback`. Plugins claiming `manifest(owns_receivers:)` veto gem-source inference for those hierarchies (ADR-9). Matching entries return `Dynamic[top]` (`Type::Combinator.untyped`).

## Cache Slice and Diagnostics

- **Cache:** [`Cache::Descriptor`](cache.md) carries `DependencyEntry(gem_name:, gem_version:, mode:)`; `Descriptor.compose` raises `Conflict` on `gem_version` or `mode` disagreement. Excluded for `disabled` and `Unresolvable` gems. Editing gem files without changing `gem_version` is not detected.
- **Diagnostics (`dynamic.dependency-source.*`):**
  - `dynamic.dependency-source.gem-not-found` (`:warning`) — gem missing from bundle.
  - `dynamic.dependency-source.budget-exceeded` (`:warning`) — once per gem tripping `budget_per_gem`.
  - `dynamic.dependency-source.boundary-cross` (`:info`) — `mode: :full` gem overlaps non-`Dynamic[top]` RBS (RBS wins; deduped per `(class, method, gem)`).
  - `dynamic.dependency-source.config-conflict` (`:warning`) — `.rigor.yml` `includes:` disagreed on `mode:` (later wins, `roots:` unioned).
