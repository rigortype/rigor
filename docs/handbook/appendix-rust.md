# Appendix — Coming from Rust

If your mental model of types was set by Rust, this appendix maps Rigor's vocabulary onto what you already know. Rust and Rigor sit at opposite ends of one axis: Rust is ahead-of-time, sound, and refuses to compile anything it cannot prove safe; Rigor analyses Ruby that already runs and stays silent on anything it cannot prove *wrong*. There is no borrow checker, no ownership, and no "it does not compile" — Rigor is an advisor over a program that already runs.

## The five-second pitch

| Question | Rust | Rigor |
| --- | --- | --- |
| When does the checker run? | At compile time; nothing runs until it passes | After the fact, on code that already runs |
| Soundness stance | Sound — a type error is a hard stop | No-false-positives — silent unless it can prove the error |
| Where do annotations live? | In source; locals inferred, signatures explicit | In `.rbs` files; whole bodies inferred |
| The "I don't know" type | (none — Rust has no escape hatch) | `Dynamic[top]` — silent at the boundary |
| Null | Does not exist (`Option<T>` instead) | `nil` exists; narrowed away like Rust narrows `Option` |
| Identity of types | Nominal, with trait coherence | Nominal + structural facets |

If "the compiler is always right and I obey it" is your reflex, the one to retrain is that Rigor is an advisor, not a gate.

## Type vocabulary mapping

| Rust | Rigor | Notes |
| --- | --- | --- |
| `i8` / `i32` / `i64` / `u32` / `usize` | `Integer` | Arbitrary-precision; no width or signedness in the type. |
| `f32` / `f64` | `Float` | `Numeric` is the common supertype. |
| `bool` | `bool` (`Constant<true> \| Constant<false>`) | Structurally a union of two constants. |
| `char` / `&str` / `String` | `String` | Ruby has one string type; no borrow distinction. |
| `()` (unit) | `nil` / `void` | `void` when the caller must ignore the result; `nil` as a value. |
| `!` (never) | `Bot` | Empty type — unreachable branches, `raise`-only bodies. |
| `Option<T>` | `T?` (`T \| nil`) | See [Option and Result](#option-and-result). |
| `Result<T, E>` | (Ruby raises) | See [Option and Result](#option-and-result). |
| `Vec<T>` / `&[T]` | `Array[T]` | |
| `HashMap<K, V>` | `Hash[K, V]` | |
| `HashSet<T>` | `Set[T]` | |
| `(i32, String)` (tuple) | `Tuple[Integer, String]` | Same per-position model. |
| `struct Point { x: i32, y: i32 }` | `Point = Data.define(:x, :y)` | See [Structs ↔ `Data.define`](#structs--datadefine). |
| `enum E { A, B(i32) }` (sum type) | union of the variants | See [Sum types and exhaustiveness](#sum-types-and-exhaustiveness). |
| `trait T { … }` | RBS `interface` (structural) | Nominal in Rust, structural in Rigor — see below. |
| `<T: Trait>` / `where T: Trait` | RBS `[T < Bound]` | |
| `dyn Trait` | a structural interface type | Dynamic dispatch over the method set. |
| `Box<dyn Any>` | `Dynamic[top]` | Silence the checker at dynamic boundaries. |
| (no literal types) | `Constant<42>` / `Constant<"hi">` | Inferred from ordinary values and pure calls. |

## Option and Result

Rust's two famous enums split cleanly in Ruby:

**`Option<T>` ↔ `T?`.** `Option<T>` maps onto `T | nil`, and narrowing mirrors `match` / `if let`:

```rust
fn length(s: Option<String>) -> usize {
    match s {
        Some(v) => v.len(),
        None => 0,
    }
}
```

```ruby
def length(s)            # s : String?  (RBS-declared)
  return 0 if s.nil?
  s.length               # s : String — nil stripped by the guard
end
```

Drop the `.unwrap()` reflex: Rigor has no in-source assertion that lies to the checker. Use a `nil?` guard (checked, not asserted), or `T.must` via `rigor-sorbet` ([Chapter 10](10-sorbet.md)).

**`Result<T, E>` ↔ exceptions.** Ruby signals failure by *raising*, not by returning a tagged value. A Rust function returning `Result<T, E>` becomes a Ruby method returning `T` that raises on error; Rigor does not track exception types or have a `?` operator. If you want value-returning errors, you *can* return `[:ok, value]` / `[:error, reason]` and match with `case`/`in` — Rigor types the `Tuple` union precisely, though raising is idiomatic Ruby.

## Narrowing — `match` / `if let`

| Rust | Rigor |
| --- | --- |
| `match x { … }` | `case x; in …` |
| `if let Some(v) = x` | `if x` (strips `nil`), or `case x; in val` |
| `if let Pat = x { … }` | `case x; in Pat => v` |
| `x as i64` | `x.to_i` / `Integer(x)` — real conversion, not a cast |
| `x.unwrap()` | `nil?` guard, or `T.must` via `rigor-sorbet` |
| `matches!(x, Pat)` | `case x; in Pat then true; else false; end`, or `is_a?` |
| `Pat if cond =>` | `in Pat if cond` |

## Sum types and exhaustiveness

A Rust `enum` whose variants carry data becomes one `Data.define` per variant plus a union, dispatched with `case`/`in`. The crucial difference is *direction*: Rust **requires** every variant to be covered and rejects a non-exhaustive `match`. Rigor does the dual — `flow.unreachable-clause` reports clauses that can never run (its subject already narrowed to `Bot`), while omitting a variant is not an error:

```ruby
case shape
in Circle    then shape.radius
in Rectangle then shape.width * shape.height
in Circle    then "…"   # flow.unreachable-clause — Circle already covered
end
```

An omitted branch may be intentional (that variant cannot reach this point), so Rigor stays silent. Add a trailing `else raise` if you want the analogue of `_ => unreachable!()`.

## Structs ↔ `Data.define`

A Rust `struct` maps onto Ruby's `Data.define` — immutable, value-equal, and member-shaped:

```rust
struct Point { x: i32, y: i32 }
let p = Point { x: 1, y: 2 };
let q = Point { x: 9, ..p };       // functional update
```

```ruby
Point = Data.define(:x, :y)
p = Point.new(1, 2)
assert_type("1", p.x)    # member value is folded, not just Integer
q = p.with(x: 9)                   # Data#with ↔ Rust's ..p update
```

Two things go beyond Rust: **member values fold** (`p.x` is `1`, not merely `Integer`), and **`Data#with`** folds overridden members into the result. Ruby's mutable `Struct` also folds member reads when fold-safe ([Chapter 6](06-classes.md)).

## Traits ↔ RBS interfaces

A Rust trait is **nominal with coherence**: a type has the trait only with an explicit `impl Trait for Type`, governed by the orphan rule. Rigor's RBS `interface` is **structural**: any object with the right methods satisfies it, with no `impl` declaration:

```rbs
interface _Drawable
  def draw: () -> String
end
```

Rigor also infers anonymous object shapes and capability roles without any declared interface (see the [structural-typing appendix](appendix-protocols-and-structural-typing.md)).

## Generics

RBS generics are more conservative than Rust's — supporting class- and method-level type parameters with bounds, without trait-bound dispatch resolution, associated types, HRTBs, or const generics:

| Rust | Rigor (via RBS) |
| --- | --- |
| `fn id<T>(x: T) -> T` | `def id: [T] (T) -> T` |
| `Vec<T>` / `HashMap<K, V>` | `Array[T]` / `Hash[K, V]` |
| `fn f<T: Ord>(x: T)` | `def f: [T < Comparable[T]] (T) -> void` |
| `impl Trait` return | a structural interface return type |

## Severity and suppression

| Rust | Rigor |
| --- | --- |
| `#![deny(warnings)]` / lint levels | `severity_profile: lenient` / `balanced` / `strict` |
| `#[allow(lint_name)]` | `# rigor:disable <rule>` |
| `#![allow(…)]` (crate-level) | `# rigor:disable-file all` |
| `cargo check` (the gate) | `rigor check lib` (the advisor) |

## What differs — and what you give up

- **Ownership and borrowing**: Ruby is garbage-collected and aliases freely; lifetimes, moves, and `&mut` exclusivity have no Rigor analogue.
- **No-null guarantee & `Result`**: `nil` still exists (though narrowed away), and Ruby raises instead of propagating `Result` with `?`.
- **Enforced exhaustiveness & trait coherence**: Rigor flags dead `case` clauses rather than missing ones, and RBS generics omit associated types, higher-ranked trait bounds, and const generics.
- **What you gain**: literal types and pure-method constant folding (`"foo".upcase` → `Constant<"FOO">`), refinement carriers (`non-empty-string`, `positive-int`, `Integer[1..9]`) without newtype wrappers, structural facets without `impl`, and zero annotation tax.

## A migration vignette

Porting a Rust `enum` with `match` and an `Option`-returning lookup:

```rust
enum Shape { Circle { radius: f64 }, Rectangle { w: f64, h: f64 } }

fn area(s: &Shape) -> f64 {
    match s {
        Shape::Circle { radius } => PI * radius * radius,
        Shape::Rectangle { w, h } => w * h,
    }
}

fn first_circle(shapes: &[Shape]) -> Option<&Shape> {
    shapes.iter().find(|s| matches!(s, Shape::Circle { .. }))
}
```

```ruby
# lib/shape.rb
Circle    = Data.define(:radius)
Rectangle = Data.define(:w, :h)

def area(s)
  case s
  in Circle    then Math::PI * s.radius * s.radius
  in Rectangle then s.w * s.h
  end
end

def first_circle(shapes)
  shapes.find { |s| s.is_a?(Circle) }   # returns Circle? (Circle | nil)
end
```

`Data.define` replaces `enum` variants, `case`/`in` narrows each arm, and `Array#find` naturally returns `Circle?`.

## What's next

- [Chapter 3 — Narrowing](03-narrowing.md) — flow rules analogous to `match` / `if let`.
- [Chapter 6 — Classes](06-classes.md) — `Data.define` and value-folding.
- [Chapter 7 — RBS and `RBS::Extended`](07-rbs-and-extended.md) — `predicate-if-true` and boundary directives.

Sibling appendices: [TypeScript](appendix-typescript.md), [PHPStan](appendix-phpstan.md), [mypy](appendix-mypy.md), [Steep](appendix-steep.md), [TypeProf](appendix-typeprof.md), [Java / C#](appendix-java-csharp.md), [Go](appendix-go.md), and [Elixir](appendix-elixir.md).
