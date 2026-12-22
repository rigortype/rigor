# Flow Contribution Bundle — `Rigor::FlowContribution`

Status: **Public read shape.** Defines the bundle shape internal flow-contribution producers (built-in narrowing rules, `RBS::Extended` annotations, and engine-wrapped plugin results) carry at a single call edge. The merge policy is specified in [flow-contribution-merger.md](flow-contribution-merger.md) and [ADR-2 § "Plugin Contribution Merging"](../adr/2-extension-api.md).

**Plugins do not construct this bundle.** Plugins use `dynamic_return` (returns a `Type`) and `narrowing_facts` (returns `Fact`s); the engine (`MethodDispatcher::PluginContribution.collect_gated_contributions`) wraps those into `FlowContribution` before merging.

## Public surface

```ruby
contribution = Rigor::FlowContribution.new(
  return_type: Rigor::Type::Combinator.constant_of(42),
  truthy_facts: [...],
  falsey_facts: [...],
  post_return_facts: [...],
  mutations: [...],
  invalidations: [...],
  exceptional: nil,
  role_conformance: [...],
  effects: Rigor::Effects::LabelSet.new(["io.db"]),
  provenance: Rigor::FlowContribution::Provenance.new(
    source_family: "plugin.my-gem",
    plugin_id: "my-gem",
    node: ast_node,
    descriptor: cache_descriptor
  )
)
```

All keyword arguments are optional (unset = asserts nothing in that dimension). Bundles are frozen on construction; collection slots are duped and frozen.

## Slot definitions

| Slot | Type | Meaning |
| --- | --- | --- |
| `return_type` | type carrier or `nil` | Normal-edge return type. A plugin's `dynamic_return` answer replaces the RBS return without diagnostic ([ADR-2](../adr/2-extension-api.md) § "Amendment 2026-09-26", [plugin.md](plugin.md)); multiple plugin answers merge per the merge policy. |
| `truthy_facts` | `Array` or `nil` | Edge-local facts holding on the truthy edge (do NOT imply falsey-edge complements). |
| `falsey_facts` | `Array` or `nil` | Dual of `truthy_facts`. |
| `post_return_facts` | `Array` or `nil` | Facts holding after normal return on every edge (`%a{rigor:v1:assert ...}`). |
| `mutations` | `Array` or `nil` | Receiver/argument mutation effects (conflicts with `pure` are diagnostics). |
| `invalidations` | `Array` or `nil` | Targeted fact invalidations beyond `mutations`. |
| `exceptional` | effect tag or `nil` | Non-returning, raising, or unreachable effect. |
| `role_conformance` | `Array` or `nil` | Capability-role conformance facts. |
| `effects` | `Rigor::Effects::LabelSet` or `nil` | Callee effect-label upper bound ([ADR-103](../adr/103-effect-labels.md) WD5). `nil` = asserts nothing; an empty `LabelSet` = positive claim of no effects (`%a{pure}`), so `#empty?` treats it as non-empty. Merged unconditionally by **union** across all tiers (no conflicts). Envelopes do not use this slot (bound to declarations via `RbsExtended::EnvelopeScanner`, [effect-summaries.md](effect-summaries.md) § Envelopes). |

## Provenance

```ruby
Rigor::FlowContribution::Provenance = Data.define(
  :source_family,  # Symbol or String — :builtin / :rbs_extended / "plugin.<id>" / ...
  :plugin_id,      # String or nil
  :node,           # AST node or nil — Prism node carrying the annotation
  :descriptor      # Rigor::Cache::Descriptor or nil — cache slice
)

Rigor::FlowContribution::Provenance.builtin
# => #<data Provenance source_family=:builtin, plugin_id=nil, node=nil, descriptor=nil>
```

`source_family` mirrors `Rigor::Analysis::Diagnostic#source_family`; `descriptor` drives cache invalidation ([`cache.md`](cache.md)).

## Equality, hashing, and emptiness

- `==` and `hash` compare all content slots plus `provenance` structurally.
- `to_h` returns a Hash of every slot plus `:provenance` (as `Provenance#to_h`).
- `empty?` is `true` iff every content slot is `nil` or an empty collection (`effects` non-`nil`—even empty `LabelSet`—is not empty; `provenance` does not count toward emptiness).

## `Rigor::RbsExtended.read_flow_contribution(method_def) -> FlowContribution | nil`

Rolls up recognised `RBS::Extended` directives on an RBS method definition (leaving empty slots `nil`) with `provenance: Rigor::RbsExtended::RBS_EXTENDED_PROVENANCE` (`source_family: :rbs_extended`):

| Directive | Bundle slot |
| --- | --- |
| `rigor:v1:predicate-if-true ...` | `truthy_facts` (`RbsExtended::PredicateEffect`) |
| `rigor:v1:predicate-if-false ...` | `falsey_facts` (`PredicateEffect`) |
| `rigor:v1:assert ...` | `post_return_facts` (`AssertEffect`) |
| `rigor:v1:assert-if-true ...` | `post_return_facts` (`AssertEffect`, `condition: :if_truthy_return`) |
| `rigor:v1:assert-if-false ...` | `post_return_facts` (`AssertEffect`, `condition: :if_falsey_return`) |
| `rigor:v1:return: ...` | `return_type` (`Rigor::Type`) |

`param: <name>` directives are intentionally excluded (use `RbsExtended.read_param_type_overrides` / `param_type_override_map`).

## Element-list flattening

`FlowContribution#to_element_list` flattens bundles into `(target, edge, kind)` elements for `FlowContribution::Merger` ([flow-contribution-merger.md](flow-contribution-merger.md)); plugin authors do not consume the element list directly.

## Stability

The constructor surface and slot names are a stable public read shape. Adding a slot requires an ADR-2 amendment and a note here; renaming or removing a slot requires a major-version bump.
