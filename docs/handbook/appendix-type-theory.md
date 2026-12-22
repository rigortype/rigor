# Appendix — Connections to Type Theory

A short bridge between Rigor's vocabulary and the formal type-theoretic
concepts you may have seen in textbooks or other type checkers. The
handbook proper is deliberately light on theory; this appendix names the
underlying ideas so you can map them onto Rigor's surface.

This page is descriptive, not normative. When the formal language here
disagrees with the [type
specification](../type-specification/README.md), the spec binds.

## Five-second pitch

| Question | Type-theory term | Rigor surface |
| --- | --- | --- |
| What is the universe of types ordered by? | Subtyping (`<:`), a partial order forming a lattice | The carrier zoo with `Top` / `Bot`, `\|` (join), `&` (meet) |
| What about types that may or may not match? | Gradual consistency (`~`) | The `Dynamic[T]` carrier and the trinary certainty `yes / no / maybe` |
| How are user types identified? | Nominal vs structural | **Nominal-first hybrid** — classes by name, plus structural facets (`interface`, `HashShape`, capability roles) |
| How are generics expressed? | Parametric polymorphism (System F-style, predicative) | RBS generics `class Array[Elem]`, method generics `def map: [U] () { (Elem) -> U } -> Array[U]` |
| How is "x is a non-empty string" expressed? | Refinement / predicate subtyping | First-class refinement carriers (`non-empty-string`, `Integer[min..max]`, …) |
| How does `if x.is_a?(String)` change `x`'s type? | Occurrence typing / flow-sensitive narrowing | Edge-aware narrowing with trinary certainty |
| What about side effects? | Effect systems | Engine-internal model (mutation, exception, escape) for narrowing, plus user-visible [effect labels](../type-specification/effect-labels.md) (`%a{pure}`, `rigor effects`) |
| Soundness or completeness? | Pick one (or neither) | **Neither in full** — Rigor optimises for no-false-positives, with a robustness-principle bias |
| Why do some features force annotations everywhere? | Decidability of inference | **The trinary `maybe`** — when inference cannot decide, Rigor stays silent rather than guessing or demanding annotations |

Rigor's design borrows freely from this catalogue while avoiding
anything that would force Ruby authors to write annotations they did not
choose to write.

## The type lattice

Rigor's types form a bounded lattice under subtyping (`<:`): `Top` is
the universal supertype, `Bot` is the empty subtype (unreachable
branches and methods that always raise), `T | U` (join) is the least
upper bound, and `T & U` (meet) is the greatest lower bound. In
set-theoretic terms, `T <: U` reads as set inclusion (`T | U` is union,
`T & U` is intersection, `T - U` is difference, which lets occurrence
typing represent "everything except `String`" as `Top - String` in an
`else` branch). Rigor does not run a full semantic-subtyping decision
procedure—its `maybe` arm absorbs undecidable cases and its
nominal-first model keeps distinct classes with identical methods
separate.

```ruby
# Top — every value inhabits it
x = something_we_know_nothing_about
assert_type("Dynamic[top]", x)  # Top widened with the Dynamic marker

# Bot — no value inhabits it; raised-only methods return Bot
def boom!
  raise "no"
end
assert_type("Dynamic[top]", method(:boom!).call)  # Method indirection; direct boom! call returns Bot

# Join — Union of two non-overlapping types
n = rand < 0.5 ? 1 : "a"
assert_type("\"a\" | 1", n)

# Meet — Intersection (rarely needed at the surface level)
# Mostly arises during refinement combinations
```

## Subtyping and gradual consistency

Static type theory uses **subtyping (`<:`)**: `Integer <: Numeric` means
every `Integer` is a `Numeric`. Gradual typing adds **consistency
(`~`)**: `Dynamic[T] ~ U` means "I do not statically know whether the
runtime value will satisfy `U`, but it is permitted to." Consistency is
reflexive and symmetric, not transitive.

Rigor exposes both relations through a **trinary certainty**:

| Certainty | Reads as | Use site |
| --- | --- | --- |
| `yes` | `T <: U` provably holds | The call is safe; no diagnostic. |
| `no` | `T <: U` provably fails | A diagnostic fires. |
| `maybe` | Cannot prove either way | No diagnostic — Rigor stays silent (robustness principle). |

```ruby
def add_one(n) = n + 1
add_one(42)                  # certainty: yes
add_one("a")                 # certainty: no — call.argument-type-mismatch fires
add_one(JSON.parse(input))   # certainty: maybe — silent
```

## Nominal vs structural typing

Java is nominal (`class Foo` and `class Bar` with identical members are
distinct); TypeScript is structural (identical shapes are
interchangeable). Rigor is **nominal-first with structural facets**:
classes are nominal by default, while RBS `interface _Foo`, `HashShape`,
`Tuple`, and Rigor's inferred **capability roles** (`_ReadableStream`,
`_RewindableStream`, etc.) provide structural matching where Ruby code
relies on duck typing.

```ruby
# Nominal — User and Admin are distinct
class User; end
class Admin; end
u = User.new
def takes_user(u) end
takes_user(Admin.new)  # call.argument-type-mismatch

# Structural via HashShape — literals get per-key types
person = {name: "Alice", age: 30}
assert_type("{ name: \"Alice\", age: 30 }", person)

# Structural via interface
def shout(thing)
  thing.upcase
end
# Rigor infers the parameter as "anything with #upcase: () -> String"
```

## Polymorphism

The Cardelli/Wegner taxonomy of polymorphism maps onto Rigor as follows:

| Polymorphism family | Rigor surface | Notes |
| --- | --- | --- |
| **Parametric** (predicative) | RBS generics `class Foo[T]`, method generics `def m: [U] (U) -> U` | No higher-rank or higher-kinded quantification at the user surface. |
| **Subtype** | `<:` over the lattice | Method calls dispatch by inferred receiver type. |
| **Ad-hoc** (overloading) | RBS method overloads (`def m: (Integer) -> Integer \| (String) -> String`) | Resolution picks the most specific arm per call site. |
| **Coercion** | Ruby coercion model (`Integer#coerce`, etc.) | Inferred from runtime semantics; not a user-visible operator. |
| **Row polymorphism** | Not exposed at the user surface | `HashShape` tracks open-vs-closed keys internally without row variables. |

## F-bounded polymorphism and self types

A method like `Object#tap` or `Object#dup` needs to return "an instance
of the actual receiver's class," not the ancestor `Object`. In type
theory this is **F-bounded polymorphism** (`T <: Comparable[T]`) or a
**self type**. Rigor honours RBS's `self` keyword (`def dup: () ->
self`) by substituting the receiver's type at the call site—so `[1, 2,
3].dup` returns `Array[Integer]` (and preserves tuple shape) rather than
widening to `Object`. RBS also parses F-bounded constraints like `[T <
Comparable[T]]`, which Rigor resolves locally when possible and falls
back to `Dynamic[top]` conservatively otherwise.

## Object shapes (`HashShape` and `Tuple`)

Without shape carriers, `{user: u, count: 3}` would widen to
`Hash[Symbol, User | Integer]` and `[1, "a"]` to `Array[Integer |
String]`, erasing per-key and per-index types. Rigor infers
`HashShape{...}` and `Tuple[...]` automatically from literals. Like
Hack's `shape(...)` and Psalm/PHPStan's `array{...}`, `HashShape` tracks
open-vs-closed key sets internally without exposing row-polymorphism
variables (`ρ`) at the user surface—keeping inferred types readable and
per-file inference fast, while leaving nominal `class` declarations as
the primary way to model domain objects.

## Variance

Rigor honours RBS's variance annotations for generic parameters:

- **Covariant (`out T`)** — `Foo[Sub] <: Foo[Sup]` when `Sub <: Sup`
  (producer / return position).
- **Contravariant (`in T`)** — `Foo[Sup] <: Foo[Sub]` when `Sub <: Sup`
  (consumer / parameter position).
- **Invariant (default)** — neither; used for mutable containers
  (`Array`, `Hash`, `Set`) because reading is covariant while writing
  (`push`, `[]=`) is contravariant.

## Refinement types and predicate subtyping

A **refinement type** restricts a base type by a predicate (e.g. `{x:
Int | x > 0}` in Liquid Types). Rather than running an SMT solver over
arbitrary formulas, Rigor exposes a curated, decidable catalogue of
refinement carriers and narrows into them automatically when
control-flow analysis proves the predicate:

| Refinement | Predicate (informally) | Base type |
| --- | --- | --- |
| `non-empty-string` | `s.size >= 1` | `String` |
| `numeric-string` | `s =~ /\A[+-]?\d+(\.\d+)?\z/` | `String` |
| `literal-string` | Provably built from literals | `String` |
| `Integer[min..max]` | `min <= n <= max` | `Integer` |
| `non-zero-int` | `n != 0` | `Integer` |
| `positive-int` | `n > 0` | `Integer` |
| `non-empty-array[T]` | `arr.size >= 1` | `Array[T]` |
| `non-empty-hash[K, V]` | `h.size >= 1` | `Hash[K, V]` |

These compose with subtyping (`positive-int <: non-zero-int <: Integer
<: Numeric`), so guarding `return 0 if s.empty?` narrows `s` to
`non-empty-string` on the following lines with zero annotations.

## Occurrence typing and pattern matching

**Occurrence typing** (Tobin-Hochstadt & Felleisen, 2008; called
*narrowing* in TypeScript) refines variable types along control-flow
edges. Rigor narrows on `is_a?`, `kind_of?`, `instance_of?`,
`respond_to?`, `nil?`, `==`, `===`, `empty?`, comparisons, `case/in`
patterns, and custom `RBS::Extended` `predicate-if-true` /
`predicate-if-false` directives, while dropping narrowed facts after
mutating calls (*fact stability*).

Unlike ML or Rust, Rigor does **not** enforce full exhaustiveness on
`case/in` today (beyond flagging dead arms with
`flow.unreachable-clause`), because Ruby has open class hierarchies,
custom `===`, and idiomatic `nil` fallthroughs that would trigger false
positives. If you want an exhaustiveness check today, call a `Bot`-typed
helper in the `else` branch:

```ruby
# RBS: def unreachable: (bot) -> bot
def unreachable(x) = raise("unreachable: #{x.inspect}")

case shape
in :circle then ...
in :square then ...
else unreachable(shape)  # fires call.argument-type-mismatch if any case remains
end
```

## Gradual typing and the gradual guarantee

Gradual typing (Siek & Taha, 2006) pairs a dynamic type with a
consistency relation (`~`) so static and dynamic code can coexist. Rigor
parameterises its dynamic carrier as `Dynamic[T]`, preserving a
best-guess `T` alongside the uncertainty marker, and operates purely
statically—it inserts no runtime contracts and implements no
Findler–Felleisen runtime *blame* tracking (when `rigor-sorbet` reads
`T.let` / `T.cast` / `T.must`, it treats them as static hints, leaving
runtime enforcement to `sorbet-runtime`).

Rigor's no-false-positives stance satisfies the **gradual guarantee**
(Siek et al., 2015): adding RBS annotations to working code does not
break previously passing call sites, and removing annotations does not
introduce new errors—if a new annotation contradicts observed behaviour,
the diagnostic fires on the annotation itself.

## Effect systems

An effect system tracks what an expression *does* alongside what it
*returns*. Rigor has an engine-internal effect model that drives
narrowing, alongside user-visible [effect
labels](../type-specification/effect-labels.md) (`%a{pure}`, `rigor
effects`):

| Engine-internal effect | What it tracks | User-visible consequence |
| --- | --- | --- |
| Mutation | `arr << x`, `h[k] = v`, ivar writes | Narrowed types lose fact stability after mutating reads. |
| Exception / non-local exit | `raise`, `throw`, `return`, `break` | The branch contributes nothing to the join; always-raising methods return `Bot`. |
| Closure escape | A block stored or yielded outside its lexical scope | Narrowings inside the block are not exported to the outer scope. |

## Soundness, completeness, and decidability

A static type system is **sound** if it catches every runtime type error
("no false negatives") and **complete** if it accepts every error-free
program ("no false positives"). By Rice's theorem you cannot have both
in full. Mainstream static languages choose sound-but-incomplete; Rigor
chooses the opposite—it only fires a diagnostic when it can **prove** an
error, staying silent (`maybe`) on anything uncertain.

That choice also shapes Rigor's inference architecture. Classical
**Hindley–Milner (HM)** achieves soundness, decidability, and *principal
types* via global unification, but only by excluding subtyping,
intersection types, rank-3+ polymorphism, and polymorphic recursion.
Because Rigor's type language already includes subtyping (`<:`),
intersections (`&`), and refinements, global HM unification is
impossible. Instead, Rigor uses a **local, AST-walking** pass that
behaves informally like **bidirectional type checking** (Pierce &
Turner, 2000; Dunfield & Krishnaswami, 2013): it *synthesises*
expression types bottom-up and *checks* them at RBS and plugin
boundaries. Whenever subtyping + intersection or dynamic values make a
constraint undecidable locally, the walker returns `maybe` instead of
guessing or demanding annotations.

## Reach, precision, and the expression problem

Two Ruby realities sit outside theoretical decidability: **reach**
(metaprogramming like `define_method`, `attr_accessor`, or Rails's
`has_many` creates methods not visible as `def` nodes in the AST) and
**precision** (naive joins over heterogeneous literals collapse into
uselessly wide unions). Rigor addresses both through its plugin
substrate and `RBS::Extended` directives—which together solve the
tool-level **expression problem** (Wadler, 1998): plugins add new type
facts about existing nominal classes *and* new analyses over existing
types without modifying Rigor's engine.

## Smaller connections, in brief

- **Type erasure vs reification:** Ruby reifies types at runtime
  (`obj.class`, `is_a?`, `respond_to?`), so occurrence typing on
  `Dynamic[T]` can safely narrow back to concrete classes.
- **Single vs multiple dispatch:** Ruby dispatches on the receiver
  alone, but RBS method overloads simulate static multiple dispatch by
  picking the most specific arm at each call site.
- **Phantom and brand types:** Nominal subclasses (`class ValidatedEmail
  < String`) and built-in refinements cover brand-type invariants
  without extra runtime cost.
- **Open-world vs closed-world assumption:** Concretely typed receivers
  are closed-world (unknown methods fire `call.undefined-method`);
  `Dynamic[T]` and explicitly open receivers (such as
  `ActiveRecord::Relation`) are open-world.
- **Equirecursive vs isorecursive types:** RBS type aliases are
  nominally recursive (`type tree = [Symbol, tree?]`), compared by name
  rather than structural unfolding.

## What Rigor does NOT model

For completeness, Rigor intentionally does **not** expose these features
at the user surface:

- **Full higher-kinded polymorphism (`F[_]` inference):** General HKT
  inference is undecidable; Rigor provides an explicit, defunctionalised
  lightweight HKT layer instead (see [Chapter
  12](12-lightweight-hkt.md)).
- **Higher-rank polymorphism (Rank-3+):** All RBS generics are
  predicative so inference never forces per-call type lambdas.
- **Polymorphic recursion:** A generic method body cannot re-instantiate
  itself at a different type argument.
- **Full dependent types:** No `Vec[n, T]` with term-level `n`;
  `Integer[min..max]` refinements cover the common range cases.
- **User-quantifiable row polymorphism:** `HashShape` tracks open/closed
  keys internally without exposing row variables `ρ`.
- **Existential `pack` / `unpack`:** Structural RBS `interface` covers
  the common "hidden type with known methods" case.
- **GADTs, linear/affine types, session types, and mechanised soundness
  proofs:** Out of scope for the current design.

## A short reading list

- Pierce, B.C. *Types and Programming Languages.* MIT Press, 2002.
  (Lattices, subtyping, variance, and core type-system vocabulary.)
- Cardelli, L. & Wegner, P. "On Understanding Types, Data Abstraction,
  and Polymorphism." *ACM Computing Surveys*, 1985. (Polymorphism
  taxonomy.)
- Canning, Cook, Hill, Olthoff & Mitchell. "F-Bounded Polymorphism for
  Object-Oriented Programming." *FPCA*, 1989. (Type-theoretic root of
  `self` types.)
- Wadler, P. "The Expression Problem." 1998. (Extensibility along both
  data and operations—motivating Rigor's plugin model.)
- Siek, J.G. & Taha, W. "Gradual Typing for Functional Languages."
  *Scheme Workshop*, 2006; and Siek, Vitousek, Cimini & Boyland,
  "Refined Criteria for Gradual Typing." *SNAPL*, 2015. (Gradual
  consistency `~` and the gradual guarantee.)
- Tobin-Hochstadt, S. & Felleisen, M. "The Design and Implementation of
  Typed Scheme." *POPL*, 2008. (Origin of occurrence typing.)
- Frisch, A., Castagna, G. & Benzaken, V. "Semantic Subtyping." *JACM*,
  2008. (Set-theoretic foundation for union, intersection, and negation
  types.)
- Pierce, B.C. & Turner, D.N. "Local Type Inference." *ACM TOPLAS*,
  2000; and Dunfield, J. & Krishnaswami, N. "Complete and Easy
  Bidirectional Typechecking for Higher-Rank Polymorphism." *ICFP*,
  2013. (Bidirectional synthesis/checking.)
- Rondon, P., Kawaguchi, M. & Jhala, R. "Liquid Types." *PLDI*, 2008.
  (Refinement types, in a stronger SMT-backed form.)
- Milner, R. "A Theory of Type Polymorphism in Programming." *JCSS*,
  1978; and Damas, L. & Milner, R. "Principal Type-Schemes for
  Functional Programs." *POPL*, 1982. (Hindley–Milner—what Rigor
  consciously trades for subtyping and expressiveness.)

## What's next

- [Chapter 2 — Everyday types](02-everyday-types.md) for the carrier zoo
  at the surface level.
- [Chapter 3 — Narrowing](03-narrowing.md) for occurrence typing in
  practice.
- [Chapter 7 — RBS and `RBS::Extended`](07-rbs-and-extended.md) for
  custom predicates and directives.
- [Chapter 8 — Understanding errors](08-understanding-errors.md) and
  [manual — Diagnostics](../manual/04-diagnostics.md) for the diagnostic
  surface.
- Sibling comparisons: [TypeScript](appendix-typescript.md),
  [PHPStan](appendix-phpstan.md), [mypy / Pyright](appendix-mypy.md),
  and [Steep](appendix-steep.md).
