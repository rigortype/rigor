# Internal Type API

Specifies the contract every Rigor type object MUST satisfy: immutability, structural equality, method surface, result value objects, wrapper composition, and routing to [`docs/type-specification/`](../type-specification/README.md) (which binds on conflict). Tracks [ADR-3](../adr/3-type-representation.md) while abstracting its two open questions (carrier shape and `?`-suffix convention).

> **Status — target vs shipped state ([ADR-92](../adr/92-normative-status-fidelity.md) WD2):**
> - **Implemented:** Identity/immutability rules, `describe(verbosity)`, `erase_to_rbs`, `accepts(other, mode:)` (via [`Rigor::Type::AcceptanceRouter`](../../lib/rigor/type/acceptance_router.rb)).
> - **Engine-internal today (not on carriers):** Subtyping/acceptance helpers (`rbs_subtype?`, `Rigor::Inference::Acceptance`) and `Rigor::Type::Combinator` compatibility predicates.
> - **Not implemented anywhere:** `normalize`, `traverse`, `consistent_with`, `equal_value`, and the structural/projection carrier methods (`has_method`, `method`, `members`, `key_type`, `value_type`, `tuple_arity`, `iterable_*`).

## Scope

Binds: Ruby surface for engine/plugins/CLI/tests; identity/equality/hashing/immutability; method-surface taxonomy and result shapes; wrapper composition; and routing to [`diagnostic-policy.md`](../type-specification/diagnostic-policy.md) (`describe`), [`rbs-erasure.md`](../type-specification/rbs-erasure.md) (`erase_to_rbs`), and [`normalization.md`](../type-specification/normalization.md) (`normalize`).

Does **not** bind concrete `Rigor::Type::*` classes or final `?`-suffix spellings (ADR-3 OQ1/OQ2).

## Identity and Immutability

- Instances MUST be `freeze`d at construction; post-construction mutation is a contract violation.
- `==`, `eql?`, and `hash` MUST be structural (independent of object identity), so instances work as hash keys. Flyweighting MAY be used for optimization but MUST NOT be relied on for correctness.
- Structural data includes discriminators: e.g., `Constant[1]` (Integer) != `Constant[1.0]` (Float).
- Codified as `_Type` in [`sig/rigor/type.rbs`](../../sig/rigor/type.rbs) (structural interface, not ADR-28 protocol). Plain-field carriers MAY use `Rigor::ValueSemantics` `value_fields`; discriminated or singleton carriers hand-write `==` / `eql?` / `hash`.

## Trinary Result Value

`Rigor::Trinary` ([`relations-and-certainty.md`](../type-specification/relations-and-certainty.md)):
- Flyweight factories `yes`, `no`, `maybe` (satisfying `equal?`, `==`, `eql?`).
- Only `yes?`, `no?`, `maybe?` return booleans (`?` convention).
- Combinators `and(other)`, `or(other)`, `negate` return `Rigor::Trinary` (`negate` maps `yes↔no`, `maybe→maybe`).
- MUST NOT be silently coerced to boolean, and `maybe` MUST NOT be promoted to `yes` by repeated evidence.

## Result Value Objects

Immutable, structurally comparable objects for relational queries carrying reason metadata:
- `subtype_of`: exposes `Rigor::Trinary` + reason metadata (fired rules, dynamic-origin facts, budget cutoffs).
- `accepts`: concrete `Rigor::Type::AcceptsResult`:
  - `trinary` (`Rigor::Trinary`), `mode` (`:gradual`; `:declared`, for a reader reporting a value against a declared type, where a `method(:sym)` value is a `Method`; `:strict` reserved), `reasons` (frozen `Array<String>`, opaque except for human logging).
  - `yes?`, `no?`, `maybe?` delegate to `trinary` (only `?` methods).
  - `with_reason(reason)` returns a new instance with `reason` appended (no-op returning `self` for `nil`/empty).
  - Structural equality on `(trinary, mode, reasons)`.
- `consistent_with`, `equal_value`: MAY return bare `Rigor::Trinary`.

## Method Surface

*(Abstract target contract; see status note above.)*

### Capability predicates
Return `Rigor::Trinary`: `string`, `integer`, `float`, `symbol`, `boolean`, `nil_value`, `array`, `hash`, `tuple`, `record`, `proc`, `callable`, `iterable`, `void`, `dynamic`, `class_object`, `module_object`.

### Refinement projections
Return `Array<Rigor::Type>` (empty = no proven witnesses): `constant_strings`, `constant_integers`, `constant_floats`, `constant_symbols`, `constant_booleans`, `constant_arrays`, `arrays`, `tuples`, `records`, `hashes`, `enum_cases`, `finite_values`.
- Unions concatenate member projections in order; intersections intersect them; `Dynamic[T]` forwards to `T` preserving dynamic-origin provenance; refinement wrappers forward and add their own witnesses.

### Relational queries
- `subtype_of(other)` → subtype-result object; `accepts(other, mode:)` → `AcceptsResult`; `consistent_with(other)` → `Trinary`; `equal_value(other)` → `Trinary`.
- Governed by [`value-lattice.md`](../type-specification/value-lattice.md) for `Dynamic[T]` (gradual consistency, not subtyping, at typed boundaries).

### Structural queries
- `has_method(name)` → `Trinary`; `method(name, scope:)` → reflection result or sentinel; `members` → [`structural-interfaces-and-object-shapes.md`](../type-specification/structural-interfaces-and-object-shapes.md) shape; `key_type`, `value_type`, `tuple_arity`, `iterable_key_type`, `iterable_value_type` → `Rigor::Type` or sentinel.

### Operations and combinators
Normalized factory `Rigor::Type::Combinator` ([`normalization.md`](../type-specification/normalization.md)):
- `union(*types)`, `intersect(*types)`, `difference(left, right)`, `complement_within(domain, type)`, `refine(base, predicate)` ([`rigor-extensions.md`](../type-specification/rigor-extensions.md)), `dynamic(static_facet)` (`dynamic(top)` = canonical `untyped`).
- `untyped?(type)` ([ADR-130](../adr/130-interface-typed-values-dispatch-under-untyped-parity.md) WD2): `true` for `Dynamic[top]` and `Dynamic` whose facet ADR-130 erases. Leniency checks MUST call `untyped?` rather than testing `Top` or comparing `untyped` (`spec/rigor/type/untyped_parity_spec.rb` scans spellings; `spec/integration/interface_parity_spec.rb` binds behavior).
- Direct constructors are internal test/migration escape hatches only; instances MUST NOT expose mutating combinators.

### Wrapper composition
Wrappers (`Dynamic[T]`, refinements, `Union`, `Intersection`, `Difference`, `Complement`, generic position carriers) MUST compose via inner `Rigor::Type` references (not inheritance), delegating per [`value-lattice.md`](../type-specification/value-lattice.md), [`type-operators.md`](../type-specification/type-operators.md), and [`rigor-extensions.md`](../type-specification/rigor-extensions.md) without stripping provenance.

### Meta operations
- `describe(verbosity)` → diagnostic string per [`diagnostic-policy.md`](../type-specification/diagnostic-policy.md), [`type-operators.md`](../type-specification/type-operators.md), [`structural-interfaces-and-object-shapes.md`](../type-specification/structural-interfaces-and-object-shapes.md), and [`rbs-erasure.md`](../type-specification/rbs-erasure.md) (`inspect` is dev-only, never for diagnostics).
- `erase_to_rbs` → conservative, valid RBS string per [`rbs-erasure.md`](../type-specification/rbs-erasure.md).
- `normalize` → idempotent; returns `self` when already normalized.
- `traverse(&block)` → deterministic walk over inner `Rigor::Type` references (no-op on leaves).
- Structural `==`, `eql?`, `hash`.

## Module Layout

- `Rigor::Type`: documentation-only module naming the duck-type contract (classes MUST NOT inherit from or `include` it for behavior/subtyping).
- Concrete classes live under `Rigor::Type::*`; `Rigor::Trinary` is top-level; `Rigor::Type::Combinator` is the production construction entry point. `sig/rigor.rbs` MUST stay consistent once stabilized.

## Stability and Versioning

Stable within a major version ([`implementation-expectations.md`](implementation-expectations.md)): capability/projection/meta lists, `subtype_of`/`accepts` result shapes, factory normalization routing, and wrapper composition. Unstable until ADR-3 resolves: scalar/object carrier shape, `?` naming convention, concrete `Rigor::Type::*` catalogue.

## Related Documents

- [`implementation-expectations.md`](implementation-expectations.md) — engine-surface contract.
- [`relations-and-certainty.md`](../type-specification/relations-and-certainty.md) — subtyping, consistency, trinary semantics.
- [`value-lattice.md`](../type-specification/value-lattice.md) — lattice identities and `Dynamic[T]`.
- [`normalization.md`](../type-specification/normalization.md) — factory normalization rules.
- [`rbs-erasure.md`](../type-specification/rbs-erasure.md) — RBS erasure.
- [`diagnostic-policy.md`](../type-specification/diagnostic-policy.md) — diagnostic taxonomy and display.
- [`type-operators.md`](../type-specification/type-operators.md) — operators and negative-fact display.
- [`structural-interfaces-and-object-shapes.md`](../type-specification/structural-interfaces-and-object-shapes.md) — interfaces, shapes, roles.
- [`rigor-extensions.md`](../type-specification/rigor-extensions.md) — refinements and composition.
- [`docs/adr/3-type-representation.md`](../adr/3-type-representation.md) — design rationale and open questions.
