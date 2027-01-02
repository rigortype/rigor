# Flow Contribution Bundle and Merge Policy

Status: **Public read / normative merge surface.** Defines `Rigor::FlowContribution` (the bundle carrying call-edge flow facts and effects) and `Rigor::FlowContribution::Merger` (deterministic folding and conflict diagnostics; [ADR-2](../adr/2-extension-api.md)).

**Plugins do not construct `FlowContribution` directly.** Plugins return types/facts from `dynamic_return` and `narrowing_facts`; the engine wraps those before merging.

## `Rigor::FlowContribution`

Immutable, frozen bundle (`FlowContribution.new(...)`, all keyword args optional):

| Slot | Type | Meaning |
| --- | --- | --- |
| `return_type` | `Rigor::Type?` | Normal-edge return type (plugin `dynamic_return` replaces RBS return without diagnostic; multiple plugin answers merge). |
| `truthy_facts`, `falsey_facts` | `Array?` | Edge-local facts (one edge does NOT imply the other's complement). |
| `post_return_facts` | `Array?` | Facts holding after normal return (`%a{rigor:v1:assert ...}`). |
| `mutations`, `invalidations` | `Array?` | Receiver/arg mutations and targeted invalidations. |
| `exceptional` | tag or `nil` | Non-returning / raising / unreachable effect. |
| `role_conformance` | `Array?` | Capability-role conformance facts. |
| `effects` | `Rigor::Effects::LabelSet?` | Callee effect-label bound (`nil` = asserts nothing; empty `LabelSet` = `%a{pure}`, non-empty for `#empty?`). Merged unconditionally by union (never conflicts; envelopes do not use this slot). |
| `provenance` | `Provenance` | `Data.define(:source_family, :plugin_id, :node, :descriptor)` (`Provenance.builtin` has `source_family: :builtin`). |

- **`==` / `hash` / `to_h`:** compare/export all content slots plus `provenance`.
- **`#empty?`:** `true` iff every content slot is `nil` or empty (`effects` non-`nil` is non-empty; `provenance` ignored).
- **`RbsExtended.read_flow_contribution(method_def)`:** rolls `predicate-if-true`/`false`, `assert*`, and `return:` directives on an RBS method into a `FlowContribution` with `source_family: :rbs_extended` (excludes `param:` directives).

## Merge Model (`FlowContribution::Merger`)

- **`#to_element_list`:** invertibly flattens non-empty slots into frozen `Element(target:, edge:, kind:, payload:, provenance:)` objects keyed by `[target, edge, kind]`.
- **`Fact(target_kind:, target_name:, type:, negative:)`:** canonical payload for `truthy_facts`, `falsey_facts`, and `post_return_facts` (`#target` returns `:self` or `[:parameter, name]`).
- **`Merger.merge(contributions) -> MergeResult`:** produces frozen `MergeResult` carrying the 8 merged slots, ordered `provenances`, and `conflicts` (`Array<Conflict>`), plus `#conflict?`, `#empty?`, `#to_h`.
- **`Conflict(target:, edge:, kind:, reason:, provenances:, message:)`:** `reason` is `:return_type_collapse`, `:exceptional_disagreement`, or `:lower_tier_contradiction`. `#to_diagnostic(path:, line:, column:, severity: :error)` builds a `Diagnostic` with `source_family: :contribution_merge`.

### Authority Tiers and Merge Rules

`Merger.tier_for(provenance)` ranks: `0` (`:builtin`) > `1` (`:rbs_extended`, `:generated`) > `2` (`:plugin`, `"plugin.<id>"`) > `3` (other). Within a tier, contributions sort by `plugin_id` (`nil` first), then input order.

- **`:return_type`:** intersect via `Type::Combinator.intersection`; `a.accepts(b).no? && b.accepts(a).no?` emits `:return_type_collapse` (same tier) or `:lower_tier_contradiction` (lower tier, keeping higher tier).
- **Fact / mutation / invalidation / role slots:** union and deduplicate by equality (facts stay edge-local).
- **`:exception`:** single-valued; unequal non-`nil` tags emit `:exceptional_disagreement` or `:lower_tier_contradiction`.
- **Round-trip invariant:** merging a single `[contribution]` preserves all slots and provenance with empty `conflicts`.

## Stability

Constructor kwargs and slot names are a stable public read shape: adding a slot requires an ADR-2 amendment; renaming/removing requires a major bump.
