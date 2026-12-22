# Appendix — The Liskov Substitution Principle

A bridge between the **Liskov Substitution Principle (LSP)**—the
classical statement of what it means for one type to substitute for
another—and Rigor's design:

> Rigor's robustness principle (Postel's law for types: strict on
> returns, lenient on parameters) **is** the LSP signature rule, reached
> from the opposite direction. LSP derives wider parameters and narrower
> returns *top-down* from "substitutability must preserve correctness."
> Rigor derives the identical asymmetry *bottom-up* from "minimise
> call-site friction and maximise downstream precision."

For a Ruby programmer worried that a type checker will fight idiomatic
code, this convergence is the reassurance: Rigor's defaults align with
the "L" of SOLID and the instincts of careful duck typing.

> **A note on the acronym.** Everywhere else in this repository "LSP"
> means the **Language Server Protocol** (`rigor lsp`). On *this* page
> only, "LSP" means the **Liskov Substitution Principle**.

This page is descriptive, not normative. When the language here
disagrees with the [type
specification](../type-specification/README.md), the spec binds.

## Five-second pitch

| LSP obligation | Ruby idiom that already honours it | Rigor surface |
| --- | --- | --- |
| A subtype may be substituted wherever the supertype is expected | Duck typing — "if it responds to the messages I send, I can use it" | Nominal-first typing + structural facets + capability roles |
| **Signature rule** — parameters contravariant, returns covariant | "Accept the widest thing you can use; return the most specific thing you can promise" | The **robustness principle** — lenient parameters, strict returns |
| **Preconditions may not be strengthened** in a subtype | An override should not reject inputs the parent accepted | Parameters widened to the largest correctness-preserving carrier |
| **Postconditions may not be weakened** in a subtype | An override should not return something less specific than the parent promised | Returns tightened to the smallest correctness-preserving carrier; `def.return-type-mismatch` |
| **Invariants must be preserved**; **history constraint** | Don't add state transitions that break the parent's invariants; respect `freeze` | Mutation-effect model + fact stability + immutable `Data.define` folding |
| Exception compatibility — no surprising new exceptions | Rescue what the contract documents | Internal exception/non-local-exit effect (not checked across overrides) |

## What LSP says (and why it applies to Ruby)

Barbara Liskov's 1987 intuition—made formal in Liskov & Wing (1994), *A
Behavioral Notion of Subtyping*—states that `S` is a subtype of `T` if
any program written in terms of `T` behaves unchanged when an `S` is
substituted for `T`. Behavioral subtyping splits into two parts:

1. **The signature rule:** overriding methods must have **contravariant
   parameters** (accept at least everything the supertype accepted),
   **covariant returns** (return at most what the supertype promised),
   and **no new exception types**.
2. **The behavioral rule:** preconditions may not be strengthened,
   postconditions may not be weakened, invariants must be preserved, and
   state transitions forbidden by the supertype remain forbidden (the
   **history constraint**).

Rubyists sometimes assume LSP is only for statically typed languages. In
fact, it is *more* load-bearing in Ruby: without a compiler enforcing
signatures, duck-typed callers depend on behavioral substitutability
holding at runtime. Rigor does not prove full behavioral subtyping, but
it shares LSP's worldview and mechanises the parts that are statically
checkable in Ruby.

## The signature rule and Rigor's robustness principle

LSP's signature rule and Rigor's robustness principle arrive at the
exact same asymmetry from opposite directions:

| Position | LSP signature rule | Rigor robustness principle |
| --- | --- | --- |
| Parameters | **Contravariant** — accept at least as much as the supertype | **Lenient** — widest correctness-preserving carrier |
| Returns | **Covariant** — return at most what the supertype promised | **Strict** — smallest correctness-preserving carrier |

- **LSP (top-down):** A caller written against `T` may pass any `T`, so
  `S` must accept at least `T` (parameters can only widen). The caller
  expects a `T` back, so `S` must return at most `T` (returns can only
  narrow).
- **Rigor (bottom-up):** Over-strict parameters force callers to litter
  code with defensive `.to_s` or `Array(x)` coercions, so Rigor infers
  parameters as wide as the body allows (using capability roles and
  structural interfaces). Over-wide returns discard precision
  downstream, so Rigor infers returns as narrow as the body provably
  produces.

```ruby
# Clause 2 / contravariant parameters: the body uses only #upcase,
# so the parameter widens to "anything that responds to upcase",
# not the nominal String. An override that accepted String only
# would be *strengthening* the precondition — an LSP violation,
# and exactly the over-strict shape clause 2 steers away from.
def shout(thing)
  thing.upcase
end

# Clause 1 / covariant returns: the body provably returns the
# receiver, so #dup returns `self` (the receiver's own type, not the
# widened Object). Returning Object would *weaken* the postcondition.
# Shape preservation through `dup` (ADR-76 WD2) keeps the precise
# tuple here rather than degrading to the nominal `Array`.
copy = [1, 2, 3].dup
assert_type("[1, 2, 3]", copy)
```

This asymmetry also aligns with
[variance](appendix-type-theory.md#variance) and [self
types](appendix-type-theory.md#f-bounded-polymorphism-and-self-types):

- **Mutable containers (`Array`, `Hash`, `Set`) are invariant.**
  `Array[Integer]` cannot substitute for `Array[Numeric]` because
  `arr.push(1.5)` uses the element type in a contravariant position
  while `arr[]` uses it covariantly. RBS declares these containers
  invariant and Rigor honours it.
- **Self types (`def dup: () -> self`) keep returns covariant.** A
  subclass inheriting `dup` returns the subclass, never widening back to
  the ancestor.
- **Capability roles encode duck-typed preconditions.** When a body only
  calls `#write`, Rigor widens the parameter to `_Writable` rather than
  requiring `IO`, so `StringIO`, `Tempfile`, and test doubles all
  qualify without weakening safety. Under the [open-world
  assumption](appendix-type-theory.md#smaller-connections-in-brief) for
  `Dynamic[T]` / `respond_to?`-narrowed receivers, Rigor also refuses to
  invent nominal preconditions the runtime never required.

## Preconditions, postconditions, and invariants in practice

At the single-method level, Rigor checks the postcondition half via
**`def.return-type-mismatch`**: if a method has a declared RBS return
type and the body's inferred return provably violates it (for example,
returning `User | nil` for `-> User`), Rigor flags the weakened
postcondition.

For **invariants and the history constraint**, Rigor's coverage is local
and operational rather than hierarchy-wide:

- **Fact stability ([effect
  systems](appendix-type-theory.md#effect-systems)):** A narrowed fact
  about a variable is invalidated after a mutating call, because the
  mutation could have broken the property the narrowing relied on.
- **Immutable value objects:** `Data.define` and frozen literals satisfy
  the history constraint by construction, and Rigor models their types
  precisely (see [Chapter 6](06-classes.md)).

## Cross-hierarchy override compatibility

Ruby itself imposes no static override discipline—a subclass can change
arity, narrow parameters, or widen returns, and Ruby will not complain
until a call hits it. Because Ruby code also uses intentional overrides
(`method_missing`, template methods, DSLs), Rigor stays silent unless
both the override and the shadowed ancestor carry authored signatures
(hand-written RBS, `rbs-inline`, or bundled RBS).

When both sides are authored, the **`def.override-*`** rule family
enforces the LSP signature rule across superclasses and
included/prepended modules:

- **`def.override-param-narrowed`** — parameter contravariance: an
  override may not narrow a parameter type.
- **`def.override-return-widened`** — return covariance: an override may
  not widen a return type.
- **`def.override-visibility-reduced`** — an override may not reduce
  inherited visibility (`public` → `protected`/`private`).

Only proven (`:no`) violations fire, and severity follows
`severity_profile:` (`lenient` → off, `balanced` → warning, `strict` →
error). Constructors and copy hooks (`initialize`, `initialize_copy`,
`initialize_dup`, `initialize_clone`) are exempt because they are
invoked on the receiver's own class via `new`/`dup`/`clone`, not
polymorphically through a parent reference.

If a subclass genuinely needs a narrower parameter type, prefer
**generics first** (e.g. `interface _Consumer[T < Message]` with
`include _Consumer[SendMailMessage]`), or keep the parameter wide and
narrow inside the body with occurrence typing; `# rigor:disable
def.override-*` is the last resort.

## What Rigor does NOT check

Rigor intentionally does **not** enforce these LSP obligations:

- **Inferred-side override compatibility:** `def.override-*` gates on
  authored signatures on both sides; inferred-vs-authored overrides,
  RBS-only ancestor chains, and singleton (`def self.`) overrides are
  not checked.
- **Exception compatibility:** Rigor tracks exceptions internally for
  control-flow analysis, but does not compare `raise`-sets across
  overrides (RBS has no standard `raises` clause).
- **Design-by-Contract formulas:** Meyer-style `require` / `ensure`
  predicates and hierarchy-wide invariant inference have no Rigor
  surface beyond type-level refinements and `RBS::Extended` predicate
  directives.
- **Hierarchy-level history constraints:** Honoured locally via fact
  stability, not enforced as a subtyping rule across classes.

See [What Rigor does NOT
model](appendix-type-theory.md#what-rigor-does-not-model) for the
broader list of deliberate boundaries.

## A short reading list

- Liskov, B. "Data Abstraction and Hierarchy." *OOPSLA '87 Addendum*,
  1988; and Liskov, B. & Wing, J.M. "A Behavioral Notion of Subtyping."
  *ACM TOPLAS*, 1994. (The substitution intuition and formal behavioral
  subtyping rules.)
- Meyer, B. *Object-Oriented Software Construction*, 2nd ed. Prentice
  Hall, 1997. (Design by Contract and inheritance rules for `require` /
  `ensure` / `invariant`.)
- Cardelli, L. & Wegner, P. "On Understanding Types, Data Abstraction,
  and Polymorphism." *ACM Computing Surveys*, 1985. (The variance and
  subtyping vocabulary.)
- Metz, S. *Practical Object-Oriented Design in Ruby* (POODR), 2nd ed.
  Addison-Wesley, 2018. (The Ruby-community statement of the "L" in
  SOLID.)

## What's next

- [Appendix — Connections to type theory](appendix-type-theory.md) for
  variance, the gradual guarantee, self types, and soundness vs
  completeness.
- [Chapter 6 — Classes](06-classes.md) for instance-side vs class-side
  typing, `self`, and `Data.define`.
- [Chapter 7 — RBS and `RBS::Extended`](07-rbs-and-extended.md) for
  authoring the contracts `def.return-type-mismatch` and
  `def.override-*` check against.
- [Chapter 8 — Understanding errors](08-understanding-errors.md) and
  [manual — Diagnostics](../manual/04-diagnostics.md) for diagnostic
  details and severity profiles.
- Sibling comparisons: [TypeScript](appendix-typescript.md),
  [PHPStan](appendix-phpstan.md), [mypy / Pyright](appendix-mypy.md),
  and [Steep](appendix-steep.md).
