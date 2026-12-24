# Inference Budgets and User-Supplied Boundaries

Rigor MUST stop inference before hard cases become global searches. Recursive methods, mutually recursive call graphs, overloaded operators, dynamic dispatch, large unions, and unconstrained structural inference all need explicit budgets. When a budget is exceeded, Rigor MUST produce an incomplete-inference result with a reason instead of silently inventing precision.

This document defines the budget categories, defaults, configuration, and the boundary-contract rule for user-supplied cutoffs. Cutoff diagnostics live in the `static.*` family (see [diagnostic-policy.md](diagnostic-policy.md)).

## Motivating example

Operator-heavy recursive code is the motivating case:

```ruby
def tarai(x, y, z)
  if x <= y
    y
  else
    tarai(
      tarai(x - 1, y, z),
      tarai(y - 1, z, x),
      tarai(z - 1, x, y)
    )
  end
end
```

Without a parameter or return contract, `<=` and `-` are too polymorphic to infer a unique domain by enumerating every Ruby class that implements them. The recursive calls also make return inference fan out. Rigor MUST detect this shape early and ask for a boundary rather than expanding the search.

## Boundary contracts

Accepted signature contracts are inference cutoffs. A simple return annotation such as `#: Integer`, a full inline `# @rbs` method type, a generated stub, or an external `.rbs` declaration all let callers use the declared return and stop recursive return inference at the method boundary. The implementation body is still checked against the contract.

This boundary is especially valuable for deep, recursive, or expensive methods. It prevents analysis from fanning out into the method body when the author has already supplied the return contract.

A `bot` return contract means the call never returns normally. Callers MUST treat it as `bot` for reachability and dead-code analysis. If implementation analysis finds a normal return path, Rigor MUST report a diagnostic against the method body, regardless of whether the `bot` came from inline `#: bot`, `# @rbs`, generated RBS, or external `.rbs`.

Implementation-side checking is independent of where the contract came from. See [overview.md](overview.md) for the inline-annotation policy that backs this rule.

## CLI behavior

CLI behavior MUST have two modes:

- **Non-interactive mode** reports an incomplete-inference diagnostic, the reason for stopping, and one or more compatible ways to add a boundary contract.
- **Interactive mode** MAY prompt the user for a boundary type, such as an rbs-inline return `#: Integer`, a full method signature, or an external RBS entry. Rigor MUST only write or modify files after explicit user confirmation.

The prompt SHOULD prefer small, ecosystem-compatible annotations. For return-only recursive cutoffs, `#: Integer` MAY be enough. When receiver or operator parameter domains are also unconstrained, Rigor MAY ask for a full method type such as `(Integer x, Integer y, Integer z) -> Integer` or suggest adding the contract in `.rbs`.

If no boundary is supplied, callers MUST NOT receive a fabricated precise type. Rigor MAY use `Dynamic[top]`, `top`, or another conservative incomplete-inference marker internally, but diagnostics and exports MUST preserve the fact that inference stopped.

When the receiver belongs to a gem the user opted into via `dependencies.source_inference:` (per [ADR-10](../adr/10-dependency-source-inference.md); analyzer contract: [`docs/internal-spec/dependency-source-inference.md`](../internal-spec/dependency-source-inference.md)), the dependency-source-inference tier MAY contribute a `Dynamic[T]` answer below the RBS tier instead of leaving the call as raw `Dynamic[top]`. The wrapping preserves the dynamic-origin provenance, so consumers MUST NOT rely on the static facet `T` as a ground-truth contract — RBS / RBS::Inline / generated stubs / plugin contracts always win on conflict, and the inferred shape is never round-tripped out as authored RBS.

The interactive prompt surface is target behavior, not a current scaffold feature. The non-interactive cutoff path is normative from v1.

## Budget table

Every budget category is configurable through `.rigor.yml` under `budgets:`, and the analyzer MUST enforce a healthy range for each entry. Values outside the accepted range produce a configuration diagnostic and the analyzer falls back to the default for that key.

| Key | Category | Default | Range |
|---|---|---|---|
| `recursion_depth` | Recursion depth | 5 | 1–32 |
| `call_graph_width` | Call-graph expansion | 16 | 1–256 |
| `overload_candidates` | Overload candidate count | 8 | 1–64 |
| `operator_ambiguity` | Operator ambiguity per call | 4 | 1–32 |
| `union_size` | Union size for joined returns | 24 | 4–256 |
| `structural_growth` | Structural requirement growth | 16 | 1–256 |
| `interface_candidates` | Named-interface candidate matches | 8 | 1–64 |
| `hash_erasure_keys` | Hash-shape literal-key union | 16 | 1–256 |
| `hash_erasure_values` | Hash-shape literal-value union | 8 | 1–256 |
| `negative_fact_display` | Retained negative-fact display | 3 | 0–32 |

The `hash_erasure_values` default is intentionally smaller than `hash_erasure_keys`: hash keys carry more identifier-like meaning than values do, so retaining wider key unions is more useful in diagnostics and erasure than retaining wide value unions. See [rbs-erasure.md](rbs-erasure.md) for how the budgets shape the erased type.

The `negative_fact_display` budget controls the omission contract documented in [type-operators.md](type-operators.md).

## Implementation status (2026-10-18)

The budget table above is **normative-for-v1 intent. As of this writing the configurable `budgets:` surface is not yet wired** — no `budgets:` key is parsed and the table's rows are not enforced. The cutoffs the engine actually applies today are the five below. Note that the four hard-coded guards are deliberately **not** rows in the `budgets:` table above — that table is the *configurable* surface, and these are fixed termination floors, so they live here instead:

| Guard | Value | Where | Configurable? |
|---|---|---|---|
| Recursion re-entry | effective depth 1 → fixpoint return summary (Kleene from `bot`, cap 3) instead of `Dynamic[top]`; value-pinned args unroll up to fuel 32 → folded constant ([ADR-55](../adr/55-recursive-return-precision.md) slices 1+2) | `ExpressionTyper#infer_user_method_return` (`BudgetTrace::RECURSION_GUARD`, `BudgetTrace::RECURSION_UNROLL_FUEL`, `BudgetTrace::RECURSION_FIXPOINT_CAP`) | No — a `(receiver, method)` re-entry guard. A `Struct` or `Data` instance receiver is keyed by its class and member names, not by its field values, so a method that recurses on a new instance (`Pt.new(x + 1).m`) meets the guard ([#3184](https://github.com/rigortype/rigor/issues/3184)); its value-pinned field values join the constant-value key below, with the 64-node value-size cap applied to the fields and to the arguments separately. The in-cycle re-entry returns the assumed **fixpoint summary** (slice 2: a Kleene iterate seeded `bot`, joined and re-evaluated up to 3 times, the final round widening `Constant→Nominal`; non-convergence collapses to today's `untyped` via `RECURSION_FIXPOINT_CAP`), so a recursive `String`-builder returns `String` with no `Dynamic` contribution. The summary is the return of the outermost frame's body under that frame's parameter bindings, so a re-entry reads it only when those bindings cover its own: every parameter of the frame holds a type that includes what the re-entry binds it to (a value pin also counts as covered by its nominal base, `2` by `Integer`), the frame's receiver includes the re-entry's, and the re-entry runs with the frame's block: no block, the method's own block parameter passed on, or a block literal whose yielded value the frame's block's covers; any other `&expression` is not covered. When an evaluation's re-entry is not covered, that evaluation is discarded and the body re-typed, once and outside the cap of 3, with every uncovered re-entry answering `Dynamic[top]` from then on; a `bot` iterate goes to the widened retry below first, and stays `bot` when that retry finds no exit either. A value-keyed re-entry is tested like any other, since the summary it would read is the outermost frame's and not that of the unroll frame it re-enters. A re-entry through a call-site `*splat` has no positional correspondence: a positional the method's own calls all pass through unchanged, by the rule below, counts as covered, and any other does not. The first frame of a signature that has an unpinned argument, under constant-argument unroll frames only, owns a summary of its own for the same reason. A body whose iterate is still `bot` is re-typed once with every argument's value pins widened (through a `HashShape`'s values, a `Tuple`'s elements and a `Union`'s members) and every parameter the method's own recursive calls rebind bound `Dynamic[top]`, so a base case the call-site values pruned is reachable and the answer does not carry one call's value for a slot the recursion changes. A parameter is rebound unless every call to the method's own name in its body passes it that same parameter read unchanged (positionals by index, keywords by name, `*rest` as `*rest`, `**rest` as `**rest`) and the body never assigns it; an omitted argument, any other splat and `...` rebind. A call through an alias of the method, or with any receiver, counts as its own; a name a block or lambda in the body declares is rebound; and a body that calls `send`, `__send__`, `public_send`, `method`, `instance_method` or `define_method` rebinds every parameter. The test is syntactic and does not follow a call to another method that recurses back. When every argument (and every field of a `Struct` or `Data` receiver) is a `Constant`, a `Tuple` of those, or a closed `HashShape` with no optional key whose values are (the call's keyword arguments arrive as one such shape), the key additionally extends with the argument *values* so distinct constant frames recurse under a hard 32-frame fuel + 64-node value-size cap (slice 1), exhausting back to the plain guard. Both remain hard, non-configurable termination caps — distinct from the configurable `recursion_depth` precision-unroll the table envisions |
| Ancestor-walk cap | 100 nodes | `ExpressionTyper::ANCESTOR_WALK_LIMIT` (implicit-self method resolution) | No |
| HKT reducer fuel | 64 steps | `Inference::HktReducer::DEFAULT_FUEL` ([ADR-20](../adr/20-lightweight-hkt.md)) | No (per-call `fuel:` argument, not `.rigor.yml`) |
| Constant-fold size | a String result of at most 4096 bytes, from every String-producing fold ([#2125](https://github.com/rigortype/rigor/issues/2125)); an Integer result (and each Integer part of a Rational or Complex result) of at most 13,606 bits, the largest bit length whose decimal rendering fits the 4096-byte String fold limit; at most 1024 elements walked out of a `Constant<Range>` receiver, an endless range counting as past it ([#2115](https://github.com/rigortype/rigor/issues/2115)) | `MethodDispatcher::ConstantFolding::INTEGER_FOLD_BIT_LIMIT` and `RANGE_ENUMERATION_LIMIT`, beside `STRING_FOLD_BYTE_LIMIT`; the checks that keep a call from running are in `MethodDispatcher::HostCallBounds`. `**` / `pow` / `<<` / `>>` and an `Integer#[]` bit slice are checked from their operands before the call runs, a Float, Rational or Complex operand read as the Integer Ruby converts it to, and so are a `String#%` / `format` width or precision, a `center` / `ljust` / `rjust` width, a `sub` / `gsub` replacement, a `Date` / `Time` `strftime` field width and an `iso8601`-family fraction-digit count ([#4195](https://github.com/rigortype/rigor/issues/4195)), all against the 4096 limit. A `floor` / `ceil` / `round` / `truncate` digit count past 4096 in magnitude is not computed when it is negative, or when the receiver is a Rational or a Time ([#4212](https://github.com/rigortype/rigor/issues/4212)). A `Date` whose year is past 3,000 bits, or whose `dup` the host refuses because it carries a fraction of a day, is not held as a constant ([#4208](https://github.com/rigortype/rigor/issues/4208)). A Range method that reads only the endpoints (`begin`, `end`, `size`, `cover?`, `===`, and `include?` / `member?` on a numeric range) folds whatever the range's size, and the no-argument `first` / `last` / `min` / `max` / `minmax` / `count` / `size` on Integer endpoints fold without materialising the range | No — a String past the byte limit declines the whole fold, every member of a union receiver included, and dispatch falls through to the `literal-string` lift or the RBS `String`; a number past the bit limit widens to its class (`2 ** 100_000_000` is `Integer`, `2 ** -100_000_000` is `Rational`) rather than to RBS `Integer#**`'s `Numeric`, and so do a rounding call with an oversized digit count and an operation answering a `Date` no constant can hold; a Range method past the walk limit declines and dispatch falls through to the RBS return type |
| `dependencies.budget_per_gem` | 5000 method definitions (range 1250–20000) | [ADR-10](../adr/10-dependency-source-inference.md) source-walk cap | **Yes** — `.rigor.yml` `dependencies.budget_per_gem:`, opt-in via `dependencies.source_inference:` |

The remaining table rows — including the cost-bearing `union_size` and `structural_growth` — are not yet enforced. The target design, the wiring plan (Layer 1 doc/spec hygiene, Layer 2 measurement-gated wiring), and the on-hit `static.*`-diagnostic policy are recorded in [ADR-41](../adr/41-inference-budget-design.md); the supporting survey is [`docs/notes/20260603-inference-budget-reality-survey.md`](../notes/20260603-inference-budget-reality-survey.md). `RIGOR_BUDGET_TRACE` exposes per-run counts of the wired guards, including the ADR-55 slice 1 `recursion-unroll-fuel` exhaustion counter and the slice 2 `recursion-fixpoint-cap` non-convergence counter.

## Cutoff categories

The initial budget categories are explicit so cutoffs are predictable:

- **Recursion depth** on the same method or mutually recursive cluster.
- **Call-graph expansion width** when a body fans out into many callees without contracts.
- **Overload candidate count** for argument-sensitive dispatch.
- **Operator ambiguity per call** when an operator like `<=` or `-` accepts many receiver types.
- **Union size** for joined inferred returns.
- **Structural requirement growth** when a capability summary keeps acquiring new members.
- **Named-interface candidate matches**, used when role inference looks for matching named interfaces (see [structural-interfaces-and-object-shapes.md](structural-interfaces-and-object-shapes.md)).

Each budget produces an incomplete-inference result with a reason rather than a fabricated precise type. This keeps the inference compatible with the "no Rigor-specific inline type syntax in Ruby code" goal: the user resolves the cutoff with an accepted RBS-shaped contract, not with a Rigor-only DSL.
