# Internal Type API

Specifies the Ruby contract for Rigor's type carriers, result value objects, and factory entry points ([ADR-3](../adr/3-type-representation.md)). [`docs/type-specification/`](../type-specification/README.md) binds on type-language semantics.

> **Status ([ADR-92](../adr/92-normative-status-fidelity.md)):**
> - **Implemented:** Identity/immutability rules, `describe(verbosity)`, `erase_to_rbs`, `accepts(other, mode:)` (routed via `AcceptanceRouter`), `Rigor::Trinary`, `Rigor::Type::AcceptsResult`, and `Rigor::Type::Combinator`.
> - **Not implemented (abstract target surface):** `normalize`, `traverse`, `consistent_with`, `equal_value`, `subtype_of`, and per-carrier capability/projection/structural query methods (`has_method`, `method`, `members`, `key_type`, `value_type`, `tuple_arity`, `iterable_*`). Subtyping and compatibility predicates currently live on `Rigor::Inference::Acceptance` and `Rigor::Type::Combinator`.

## Scope

Binds: immutability, structural identity, `Trinary`, `AcceptsResult`, `Combinator` factory normalization, wrapper composition, and routing to [`diagnostic-policy.md`](../type-specification/diagnostic-policy.md) (`describe`) and [`rbs-erasure.md`](../type-specification/rbs-erasure.md) (`erase_to_rbs`).

Does **not** bind concrete `Rigor::Type::*` carrier classes or `?`-suffix spellings (ADR-3 open questions).

## Identity and Immutability

- Every type object MUST be `freeze`d at construction; post-construction mutation is a contract violation.
- `==`, `eql?`, and `hash` MUST be structural (independent of object identity) and include discriminators (e.g. `Constant[1] != Constant[1.0]`). Flyweighting MAY be used for optimization but MUST NOT be required for correctness.
- Carriers conform to `_Type` in [`sig/rigor/type.rbs`](../../sig/rigor/type.rbs). `Rigor::Type` is a documentation-only namespace (carriers MUST NOT inherit from or `include` it for behaviour).

## `Rigor::Trinary`

Three-valued logic ([`relations-and-certainty.md`](../type-specification/relations-and-certainty.md)):

- Flyweight factories `Trinary.yes`, `Trinary.no`, `Trinary.maybe` (satisfying `equal?`, `==`, `eql?`) and `Trinary.from_symbol`.
- Only `yes?`, `no?`, `maybe?` return booleans (`?` convention).
- Combinators `and(other)`, `or(other)`, `negate` (`yes ↔ no`, `maybe → maybe`) return `Rigor::Trinary`.
- MUST NOT be implicitly coerced to boolean; `maybe` MUST NOT be promoted to `yes` by repeated evidence.

## `Rigor::Type::AcceptsResult`

Immutable, structurally comparable result object for `accepts(other, mode:)`:

- Fields: `trinary` (`Rigor::Trinary`), `mode` (`:gradual`, `:declared`, or reserved `:strict`), `reasons` (frozen `Array<String>`, display/logging only).
- `yes?`, `no?`, `maybe?` delegate to `trinary` (only `?` predicates).
- `with_reason(reason)` returns a new instance with `reason` appended (returns `self` on `nil`/empty).
- Structural equality compares `(trinary, mode, reasons)`.

## `Rigor::Type::Combinator` and Composition

- Production code MUST construct types through `Rigor::Type::Combinator` (`top`, `bot`, `untyped`, `nominal_of`, `singleton_of`, `constant_of`, `union`, `intersection`, `difference`, `complement_within`, `refine`, `dynamic`, …), which routes normalization per [`normalization.md`](../type-specification/normalization.md). Direct carrier constructors are internal only; instances MUST NOT expose mutating combinators.
- `Combinator.untyped?(type)` ([ADR-130](../adr/130-interface-typed-values-dispatch-under-untyped-parity.md)) returns `true` for `Dynamic[top]` and any `Dynamic` whose facet erases to `untyped`. Leniency checks MUST use `untyped?` rather than comparing against `Top` or `untyped`.
- Wrappers (`Dynamic[T]`, refinements, `Union`, `Intersection`, `Difference`, `Complement`, generic carriers) MUST compose via inner `Rigor::Type` references (not inheritance) and preserve provenance.

## Carrier Operations and Stability

- `describe(verbosity)` renders diagnostic strings per [`diagnostic-policy.md`](../type-specification/diagnostic-policy.md), [`type-operators.md`](../type-specification/type-operators.md), and [`rbs-erasure.md`](../type-specification/rbs-erasure.md) (`inspect` is debug-only).
- `erase_to_rbs` returns a conservative, valid RBS string per [`rbs-erasure.md`](../type-specification/rbs-erasure.md).
- **Stable within a major version:** `Trinary`, `AcceptsResult`, `Combinator` factory normalization routing, `describe`/`erase_to_rbs`/`accepts` routing, and wrapper composition. Concrete `Rigor::Type::*` classes remain internal until ADR-3 resolves.
