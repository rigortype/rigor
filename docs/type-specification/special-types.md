# Special Types

Rigor distinguishes several special types that have specific semantic roles and are not interchangeable. The lattice in which they live is defined in [value-lattice.md](value-lattice.md).

## `top`

`top` is the greatest type for any Ruby value. It is useful when a value exists but Rigor has no useful static structure for it.

Using a value of type `top` is still checked. A method call on `top` MUST be accepted only when the method is known to be available for every possible inhabitant, or when a plugin supplies a stronger fact.

`top` plays the role of TypeScript's `unknown` for the safe-top axis: a value of type `top` can hold any Ruby value, but the analyzer requires a guard, signature, or plugin fact before it can be used. Diagnostics for unguarded calls on `top` belong to the `static.*` family (see [diagnostic-policy.md](diagnostic-policy.md)) — **a reserved family with no implemented identifiers as of this writing**; an unguarded `top` call is not diagnosed today.

## `bot`

`bot` is the empty type. It appears in unreachable branches, methods that always raise, exits, failed pattern matches, and contradictory refinements.

`bot` is useful for control-flow analysis because joining `bot` with a real branch leaves the real branch unchanged: `T | bot = T`.

For return contracts, `bot` satisfies every result contract because no normal value is produced. A method body that always raises, exits, or loops forever is therefore compatible with a `void` return contract. The reverse is not true: a `void` result is **not** a proof of non-returning control flow and does **not** satisfy a `bot` return contract.

## `untyped` and `Dynamic[T]`

`untyped` is the dynamic type. It is consistent with every type:

```text
consistent(untyped, T)
consistent(T, untyped)
```

Rigor's internal representation is more precise:

```text
untyped = Dynamic[top]
```

`Dynamic[T]` combines two facts:

- the value crossed a gradual boundary or otherwise came from unchecked information;
- the current control-flow analysis can still prove the static facet `T`.

A fact the analysis has withdrawn is therefore not kept as a facet. ADR-135's mutable-value floor leaves a container element it cannot vouch for as `Dynamic[top]`, not `Dynamic[Integer]`: dispatch and overload selection read the facet, so a facet kept there certified the withdrawn class through every derived value ([#4016](https://github.com/rigortype/rigor/issues/4016)). A singleton-opened value's result still keeps one, an open bug ([#4017](https://github.com/rigortype/rigor/issues/4017)).

`Dynamic[T]` is **not** surface RBS syntax and MUST NOT be accepted as an ordinary user-authored type. It is an implementation form. The full algebra (joins, intersections, differences, generic-slot preservation) is in [value-lattice.md](value-lattice.md).

### Subtyping versus consistency

Subtyping and method availability are checked against the static facet `T` when Rigor has one. Gradual consistency, not subtyping, is what allows a dynamic value to cross a typed boundary. See [relations-and-certainty.md](relations-and-certainty.md).

### Operations on raw `Dynamic[top]`

Operations on raw `Dynamic[top]` MUST NOT create false precision. A method call on raw `untyped` returns `Dynamic[top]` unless Rigor has an explicit refinement, signature, or plugin-provided rule. Assigning a dynamic-origin value to a precise type is allowed at a gradual boundary, but Rigor MUST retain enough provenance to explain that the value passed through unchecked code.

### Dynamic-origin sources

Rigor SHOULD distinguish dynamic-origin sources for diagnostics, even though the type relation is the same for all of them:

- explicit `untyped` in RBS, rbs-inline, or Steep-compatible annotations;
- missing external signatures or implicit unknown library facts;
- analyzer limits, failed inference, or plugin-declared dynamic behavior;
- opt-in dependency-source inference per [ADR-10](../adr/10-dependency-source-inference.md) (analyzer contract: [`docs/internal-spec/dependency-source-inference.md`](../internal-spec/dependency-source-inference.md)): gems listed under `dependencies.source_inference:` whose Ruby implementation Rigor walks as a fallback below the RBS tier. The wrapper preserves the fact that the proof came from third-party source rather than from a contract the gem author committed to. Diagnostics emitted on this path use the `dynamic.dependency-source.*` prefix family (see [diagnostic-policy.md](diagnostic-policy.md)).

Diagnostics MAY use these distinctions to explain whether a `Dynamic[T]` came from a deliberate gradual boundary, a missing signature, or an opt-in gem-source walk.

### Strict modes

Strict dynamic modes MAY report dynamic-to-precise assignments, arguments, returns, and generic-slot leaks such as `Array[Dynamic[top]]`. Strict static modes MAY additionally report method calls or branch proofs whose safety depends on dynamic-origin facts rather than checked static facts.

## `void`

> **Status — the value-context diagnostic is implemented, direct and transitive; distinct-`void`
> machinery is not.** The engine translates RBS `void` to **`top`**
> ([`rbs_type_translator.rb`](../../lib/rigor/inference/rbs_type_translator.rb),
> `RBS::Types::Bases::Void => :translate_top`), which is RBS's own definition — "They are all
> equivalent for the type system; they are all *top type*" (`docs/syntax.md` § "`void`,
> `boolish`, or `top`?"). So the widening half of this section holds: an author's `void`
> return is not typed as the body's inferred value, and a caller cannot silently depend on it.
>
> The **value-context diagnostic now exists** for the direct case:
> [ADR-100](../adr/100-static-diagnostic-family-and-void-origins.md) added the `void_origins`
> side-table (populated in the return-typing tier where `void → top` widens) and the
> `static.value-use.void` check rule (`static.value-use.*` in
> [diagnostic-policy.md](diagnostic-policy.md) § "Identifier taxonomy"). It fires when a `top`
> recovered from an **author-declared `-> void`** return, resolved on the direct-dispatch path,
> is used in value context (an assignment right-hand side, a call receiver, or a call argument),
> and is materialized as `top` for downstream recovery. It ships behind the `use-of-void-value`
> `bleeding_edge:` feature because a new required diagnostic is an
> [ADR-50](../adr/50-release-engineering-and-stability-strategy.md) WD1 compatibility change.
>
> The **transitive** case (a value returned through a method whose own signature declares
> nothing) is implemented per the ADR-100 WD4 addendum: a lazy per-`def` void-tail summary,
> consulted result-independently at the dispatch choke point, records the same `void_origins`
> entry with the author's `-> void` leaf as the origin — a `def` admits only when the void tail
> is its sole return path, so a method that can return anything else never fires.
>
> What is still **not** implemented: no `void` carrier, no generic-slot preservation, and no
> `void | bot` normalization; the sibling unguarded-call-on-`top` diagnostic
> (`static.value-use.top`, the `top` section below) has no implementation yet. The
> intent is retained per [ADR-1](../adr/1-types.md) § "Special RBS types … must be handled with
> type-theoretic clarity rather than as ad hoc aliases".

`void` is **not** an ordinary value type in Rigor. It is a result marker for expressions whose return value should not be used.

RBS treats `void`, `boolish`, and `top` equivalently for many type-system purposes. Rigor keeps `void` distinct internally so it can diagnose value use:

```ruby
result = VoidBox.new.log("hello")
# `VoidBox#log` is declared `(String) -> void`; assigning the value, or sending methods to it, is suspicious.
```

(`Kernel#puts`, the value-context example in older drafts of this section, is declared `-> nil` in RBS core, so it infers `nil` and never fires this diagnostic. The rule's trigger is a method whose author wrote `-> void`.)

### Rules

- `void` is valid in method and proc return positions.
- A `bot` implementation path is compatible with `void`; a `void` implementation path is not compatible with `bot`.
- `void | bot` normalizes to `void` in result summaries because the `bot` path contributes no normal value.
- `void` is valid as a generic argument, block parameter, or callback return only when preserving an existing RBS signature.
- Rigor SHOULD NOT infer or author new `void` slots inside ordinary unions, optionals, records, tuples, or parameter types.
- When imported RBS places `void` in a generic slot, Rigor MUST preserve the slot. Reading from that slot produces a `void` result marker, and using that result follows the ordinary `void` value-context rule.

### Statement context vs value context

- In statement context, a `void` result is accepted.
- In value context, a `void` result MUST produce a primary "use of void value" diagnostic and is materialized as `top` for downstream recovery.
- Recovery from a `void` value SHOULD suppress immediate cascading diagnostics such as "method on `top`" for the same expression unless the user has requested cascading output.

The recovery rule means a `void` value reaches `top`, not a stricter or weaker substitute. Rigor's contribution on top of the RBS rule is to record that the value reached the position by recovery from `void` and to surface that as a primary diagnostic, so the analyzer can explain *why* a `top` appeared and the user can fix the call site rather than learning to live with a generic `top`.

## `nil`, `NilClass`, and optional types

`nil` is the singleton nil value. `T?` is normalized to `T | nil` (see [normalization.md](normalization.md)).

`NilClass` is a nominal RBS type, but Rigor SHOULD prefer the singleton `nil` internally whenever it can prove the exact value. Export SHOULD prefer `nil` for singleton nil and preserve `NilClass` only when it came from an explicit external signature.

Optional-key absence in hash shapes does **not** add `nil` to the value type. Absence is not a stored value. Hash-shape erasure rules are in [rbs-erasure.md](rbs-erasure.md).

## `bool`, truthiness, and `boolish`

`bool` is `true | false`.

Ruby conditionals accept any value as a truth value: only `false` and `nil` are falsey. Rigor models this as a flow-sensitive predicate over types (see [control-flow-analysis.md](control-flow-analysis.md)), not by widening every condition to `bool`.

RBS `boolish` is an alias of `top`. Rigor SHOULD erase truthiness-accepting callback return types to `boolish` when matching an existing RBS signature, but internally it SHOULD retain the actual return type when possible.
