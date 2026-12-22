# Flow Contribution Merger

Status: **Normative.** Pins the merge policy combining `FlowContribution` bundles from built-in narrowing rules, `RBS::Extended` annotations, and plugins into a `MergeResult` ([ADR-2 § "Plugin Contribution Merging"](../adr/2-extension-api.md)).

Contributions MUST **merge deterministically** (never first-wins / last-wins), and **contradictions** MUST surface as **diagnostics** rather than silent overrides.

## Public namespaces (drift-pinned)

All namespaces below are pinned in [`spec/rigor/public_api_drift_spec.rb`](../../spec/rigor/public_api_drift_spec.rb).

### `Rigor::FlowContribution#to_element_list`

Mechanically and invertibly flattens non-empty slots into `Element` objects keyed by `(target, edge, kind)`:

| slot | edge | kind | target |
| --- | --- | --- | --- |
| `return_type` | `normal` | `return_type` | `:return` |
| `truthy_facts` | `truthy` | `truthy_fact` | per-fact (`#target` or payload) |
| `falsey_facts` | `falsey` | `falsey_fact` | per-fact (`#target` or payload) |
| `post_return_facts` | `post_return` | `post_return_fact` | per-fact (`#target` or payload) |
| `mutations` | `normal` | `mutation` | per-mutation (`#target` or payload) |
| `invalidations` | `normal` | `invalidation` | per-fact (`#target` or payload) |
| `exceptional` | `exceptional` | `exception` | `:raise` |
| `role_conformance` | `normal` | `role` | per-role (`#target` or payload) |

### `Rigor::FlowContribution::Element`

Frozen `Data.define(:target, :edge, :kind, :payload, :provenance)`. Validates `edge` and `kind` against `ELEMENT_VALID_EDGES` / `ELEMENT_VALID_KINDS`. `#merge_key` returns `[target, edge, kind]`.

### `Rigor::FlowContribution::Conflict`

Frozen `Data.define(:target, :edge, :kind, :reason, :provenances, :message)`. `reason` is one of:
- `:return_type_collapse` — same-tier return types with empty intersection;
- `:exceptional_disagreement` — same-tier non-`nil` exceptional effects that disagree;
- `:lower_tier_contradiction` — lower-tier contribution contradicts/weakens a higher-tier proof.

`#to_h` renders for formatters; `#to_diagnostic(path:, line:, column:, severity: :error)` builds a `Rigor::Analysis::Diagnostic` with `source_family: :contribution_merge` and kebab-cased `rule` (e.g. `[contribution_merge.return-type-collapse]`).

### `Rigor::FlowContribution::MergeResult`

Frozen value object carrying the eight `FlowContribution` content slots, ordered `provenances`, and `conflicts` (`Array<Conflict>`), plus `#conflict?`, `#empty?`, and `#to_h`.

### `Rigor::FlowContribution::Merger`

- `Merger.merge(contributions)` → `MergeResult`.
- `Merger.tier_for(provenance)` → integer authority tier.

### `Rigor::FlowContribution::Fact`

Canonical payload for `truthy_facts`, `falsey_facts`, and `post_return_facts` ([ADR-7 § "Slice 4-A"](../adr/7-v0.1.0-slice-decisions.md)):

| Field | Purpose |
| --- | --- |
| `target_kind` | `:parameter` or `:self` (extensible to `:local`, `:ivar`, `:result`). |
| `target_name` | Non-nil `Symbol` (parameter name or `:self`). |
| `type` | `Rigor::Type::*` narrowed toward (or away from when `negative` is true). |
| `negative` | `true` for `~T` (`predicate-if-true x is ~Integer`); `false` for positive. |

`#target` returns `:self` or `[:parameter, name]`, grouping facts for the same target regardless of source family.

### Translation boundaries

- `Rigor::RbsExtended::PredicateEffect#to_fact`: class-name effects lift to `Nominal[<class>]`; refinements pass `refinement_type`. Edge is encoded by the slot (`truthy_facts` / `falsey_facts`).
- `Rigor::RbsExtended::AssertEffect#to_fact`: same shape; `condition` routes the slot at `read_flow_contribution` (`:always` → `post_return_facts`, `:if_truthy_return` → `truthy_facts`, `:if_falsey_return` → `falsey_facts`).
- Plugin contributions: `narrowing_facts` returns `Array<Fact>` (wrapped into `post_return_facts`); `dynamic_return` returns a `Type` (wrapped into `return_type`).

## Authority tiers

| Tier | Source family | Notes |
| --- | --- | --- |
| `0` | `:builtin` | Core Ruby semantics + accepted RBS contracts. |
| `1` | `:rbs_extended`, `:generated` | `RBS::Extended` directives and generated signatures/metadata. |
| `2` | `:plugin`, `plugin.<id>` | Plugin contributions. |
| `3` | anything else | Unknown (lowest priority). |

`MethodDispatcher#resolve_site` consults the plugin tier ahead of `RbsDispatch`: when a plugin's `dynamic_return` answers, the RBS return is not a merge input ([ADR-2](../adr/2-extension-api.md) § "Amendment 2026-09-26", [plugin.md](plugin.md)). Within a tier, contributions sort by `plugin_id` alphabetically (`nil` first), then input order.

## Composition rules

- **`:return_type`:** Intersect via `Rigor::Type::Combinator.intersection`. Collapse is detected when `a.accepts(b).no? && b.accepts(a).no?` (same tier → `:return_type_collapse`; lower tier → `:lower_tier_contradiction`, keeping higher tier). Non-nominal collapse cases (e.g., Tuple or structural intersections) are not yet detected by this heuristic.
- **`:truthy_fact` / `:falsey_fact` / `:post_return_fact`:** Edge-local (true-edge does not imply false-edge complement); accumulate and dedupe by equality.
- **`:mutation` / `:invalidation` / `:role`:** Union, deduped by equality.
- **`:exception`:** Single-valued; unequal effects raise `:exceptional_disagreement` (same tier) or `:lower_tier_contradiction` (lower tier).

## Round-trip property

```ruby
elements = contribution.to_element_list
merged   = Rigor::FlowContribution::Merger.merge([contribution])
# `merged` preserves all slots + provenance with empty `conflicts`.
```
