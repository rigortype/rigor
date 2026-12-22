# Appendix — Coming from Java or C#

If your mental model of static types was set by **Java 21** (records, sealed types, pattern-matching `switch`) or **modern C#** on .NET 8 (nullable reference types, records, `switch` expressions, declaration-site variance), this appendix maps Rigor's vocabulary onto what you already know.

Both languages bring nearly the same reflexes to Ruby — nominal-first, annotate-everything, generics, records, sealed hierarchies — so one page serves both, with the places Java and C# diverge called out inline. The single biggest shift is direction: you annotate first and the compiler infers locally; Rigor infers first and asks for annotations only at the edges.

## The five-second pitch

| Question | Java / C# | Rigor |
| --- | --- | --- |
| Where do annotations live? | In source, on every declaration | In `.rbs` files alongside `.rb` |
| Who writes them? | The author (always) | The author OR inference |
| Default for an unannotated value | No unannotated value (except `var` locals) | Inferred precisely or `Dynamic[top]` |
| Identity of types | Nominal (`implements` / `: IFace`) | Nominal + structural facets |
| Inference scope | Local only (`var`) | Whole-method body, across `def` boundaries |
| When do diagnostics fire? | Whenever a type does not check | Only when Rigor can **prove** the unsoundness |

Java and C# are *ahead-of-time, soundness-first*: nothing runs until every declaration type-checks. Rigor analyses Ruby that already runs and stays silent on anything it cannot prove wrong. The reflex to retrain is "the type checker is a gate the program must pass": in Rigor the program already runs, and the analyzer is an advisor that speaks only when it is sure.

## Type vocabulary mapping

| Java | C# | Rigor | Notes |
| --- | --- | --- | --- |
| `String` | `string` | `String` | Display drops `Nominal[]`. |
| `int` / `long` | `int` / `long` | `Integer` | Ruby integers are arbitrary-precision; no width split. |
| `double` / `float` | `double` / `float` | `Float` | `Numeric` is the common supertype. |
| `boolean` | `bool` | `bool` (`Constant<true> \| Constant<false>`) | Structurally a union of two constants. |
| `null` | `null` | `nil` (`Constant<nil>`) | Ruby has one no-value; C#'s `null` and `default` collapse to `nil`. |
| `Object` | `object` | `Object` / `Top` | `Top` is the universal supertype when you mean "anything". |
| `void` | `void` | `void` | Same idea — caller must not consume the value. |
| (none) | (none) | `Bot` | Empty type — unreachable branches, `raise`-only bodies. |
| `Object` (untyped boundary) | `dynamic` | `Dynamic[top]` | C#'s `dynamic` is the closest analogue — the "be silent here" carrier. |
| `T[]` / `List<T>` | `T[]` / `List<T>` / `IEnumerable<T>` | `Array[T]` | |
| `Map<K, V>` | `Dictionary<K, V>` | `Hash[K, V]` | |
| `Set<T>` | `HashSet<T>` | `Set[T]` | |
| `record Point(int x, int y)` | `record Point(int X, int Y)` | `Point = Data.define(:x, :y)` | See [Records ↔ `Data.define`](#records--datadefine). |
| `Optional<T>` | `T?` (nullable reference type) | `T?` (`T \| nil`) | Java models it as a container; C# as a modifier. See [Nullability](#nullability). |
| `enum Color { RED, GREEN }` | `enum Color { Red, Green }` | `Constant<:red> \| Constant<:green>` | Symbol union; [`rigor-mangrove`](../../plugins/) types enum DSLs. |
| `sealed interface … permits …` | `abstract` + sealed hierarchy | union of the subtypes | See [Sealed types and exhaustiveness](#sealed-types-and-exhaustiveness). |
| `<T>` (generic) | `<T>` (generic) | RBS `[T]` type parameter | |
| `? extends T` (use-site) | `out T` (declaration-site) | covariant `[out T]` parameter | |
| `? super T` (use-site) | `in T` (declaration-site) | contravariant `[in T]` parameter | |
| `var x = …` | `var x = …` | (inferred automatically) | Rigor infers *all* locals and method bodies. |
| (no literal types) | (no literal types) | `Constant<42>` / `Constant<"hi">` | Neither language has literal types; inferred from values and pure calls. |

## Nominal-first vs inference-first

In Java and C#, a value's type is whatever its declaration says. `var` is *local* inference — it never crosses a method boundary, so parameter and return types are always authored.

Rigor turns this around. It infers across the whole method body and *through* in-source `def` boundaries — a method with no `.rbs` still binds its callers to the return type inferred from its body:

```ruby
def classify(n)
  return :zero     if n.zero?
  return :positive if n.positive?
  :negative
end

result = classify(7)   # Constant<:positive> | Constant<:negative>
```

The C# equivalent demands parameter and return annotations, and still returns `string` rather than a three-way literal union:

```csharp
string Classify(int n) =>
    n == 0 ? "zero"
  : n > 0  ? "positive"
  :          "negative";
```

When you do need a signature — at a public boundary, or to *enforce* a parameter shape — it goes into `sig/<file>.rbs`, never into `.rb`.

## Narrowing — `instanceof`, `is`, pattern `switch`

Both languages have flow-sensitive narrowing and pattern binding (`instanceof String s`, `is string s`). Rigor has direct analogues:

| Java | C# | Rigor |
| --- | --- | --- |
| `if (x != null)` | `if (x is not null)` | `if x` (strips `false` / `nil`) or `unless x.nil?` |
| `x instanceof String` | `x is string` | `x.is_a?(String)` |
| `x instanceof String s` | `x is string s` | `case x; in String => s` |
| `switch (x) { case Foo f -> … }` | `switch (x) { case Foo f => … }` | `case x; in Foo => f` |
| `(Foo) x` (cast) | `(Foo)x` (cast) | No in-source cast — `is_a?` guard, or `T.cast` via `rigor-sorbet` |
| `Objects.requireNonNull(x)` | `x!` (null-forgiving) | No in-source assertion — `unless x.nil?`, or `T.must` via `rigor-sorbet` |
| `boolean` predicate method | `bool` predicate method | `%a{rigor:v1:predicate-if-true x is Foo}` |

The reflex to drop is the **cast** (`(Foo) x` or `x!`). In Rigor, add a checked guard (`unless x.nil?; x.upcase; end`), tighten an `.rbs`, or opt into `rigor-sorbet` ([Chapter 10](10-sorbet.md)).

## Records ↔ `Data.define`

A Java `record` or C# positional `record` maps almost exactly onto Ruby's `Data.define` — an immutable, value-equal, member-shaped aggregate:

```csharp
// modern C#
record Point(int X, int Y);
var p = new Point(1, 2);
var q = p with { X = 9 };  // non-destructive update
```

```ruby
Point = Data.define(:x, :y)
p = Point.new(1, 2)
assert_type("1", p.x)   # member value is folded, not just Integer
q = p.with(x: 9)                  # Data#with ↔ C#'s `with` expression
```

Two things go further than either language:

- **Member values fold.** `Point.new(1, 2).x` is `1`, not merely `Integer`. Java and C# erase the literal at construction; Rigor keeps it (subject to the folding budget).
- **`with` is first-class.** Ruby's `Data#with` is the direct analogue of C#'s `with` expression, and Rigor types the result with the overridden member folded in.

Ruby's mutable `Struct` also folds member reads when fold-safe and widens past aliasing or non-straight-line mutation ([Chapter 6](06-classes.md)).

## Nullability

This is the one axis where Java and C# diverge enough to matter:

- **C#** (nullable reference types): `string?` is a *type modifier* tracked flow-sensitively. This is almost exactly Rigor's `T?` (`T | nil`):

```ruby
def length(s)            # s : String?  (RBS-declared)
  return 0 if s.nil?
  s.length               # s : String — nil stripped by .nil?
end
```

- **Java**: there is no nullable type; you reach for `Optional<T>` (a container you `.map` / `.orElse` through) or an unenforced `@Nullable`. When porting Java `Optional<T>`-returning code, idiomatic Ruby uses a plain `T?` return plus a `nil?` guard at the call site.

Unlike C#, Rigor's nullability is **always on** and **never forces** you: there is no nullable context to enable, no `!` operator, and `possible-nil` fires only when Rigor can prove `nil` reaches a call.

## Generics and variance

RBS generics are more conservative than Java's or C#'s — they support class- and method-level type parameters with bounds, without eager call-site target-typing:

| Java | C# | Rigor (via RBS) |
| --- | --- | --- |
| `<T> T id(T x)` | `T Id<T>(T x)` | `def id: [T] (T) -> T` |
| `List<? extends Animal>` (use-site) | `IEnumerable<out Animal>` (declaration-site) | covariant `[out T]` parameter |
| `Consumer<? super Cat>` (use-site) | `IComparer<in Cat>` (declaration-site) | contravariant `[in T]` parameter |
| `<T extends Comparable<T>>` | `where T : IComparable<T>` | `[T < Comparable[T]]` bound |

RBS uses declaration-site variance like C#, with a narrower surface; Rigor leans on structural facets and refinements where Java reaches for wildcards.

## Sealed types and exhaustiveness

Java's `sealed interface … permits` and C#'s sealed hierarchies make a non-exhaustive `switch` a compile error. Rigor models a closed set of subtypes as a union and works from the **dual** side: `flow.unreachable-clause` fires when a `case`/`when` or `case`/`in` clause is provably dead (its subject already narrowed to `Bot` by prior clauses):

```ruby
case shape
in Circle    then shape.radius
in Rectangle then shape.width * shape.height
in Circle    then "…"   # flow.unreachable-clause — Circle already covered
end
```

A non-exhaustive `case` is not an error in Rigor — an omitted variant may be unreachable here, and Rigor will not frighten working code over it. Add a trailing `else raise` if you want missing-arm safety.

## Where Java and C# differ — and what you give up

- **Variance**: C# is declaration-site (`in` / `out`) like RBS (`[in T]` / `[out T]`); Java is use-site (`? extends` / `? super`). RBS's generics surface is narrower than both, leaning on structural facets for many wildcard use cases.
- **`dynamic`**: C# has a genuine `dynamic` type (direct analogue of `Dynamic[top]`); Java's `Object` + reflection has no "silence the checker" semantics.
- **Value types & checked exceptions**: C#'s `struct` / `record struct` value semantics and Java's `throws` clauses have no Rigor analogue.
- **What you give up**: enforced `switch` exhaustiveness, compiler-forced nullability warnings, and decades of JetBrains / Visual Studio IDE depth (`rigor lsp` is younger).
- **What you gain**: literal types and pure-method constant folding (`"foo".upcase` → `Constant<"FOO">`), first-class refinement carriers (`non-empty-string`, `positive-int`, `Integer[1..9]`, `numeric-string`) without value-object wrappers, structural `interface` facets without `implements`, and zero annotation tax.

## A migration vignette

Porting a C# sealed `Shape` hierarchy with a `switch` expression:

```csharp
abstract record Shape;
record Circle(double Radius)         : Shape;
record Rectangle(double W, double H) : Shape;

double Area(Shape s) => s switch {
    Circle c    => Math.PI * c.Radius * c.Radius,
    Rectangle r => r.W * r.H,
    _           => throw new ArgumentException(),
};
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
```

`Data.define` replaces `record` (with folded member reads), `case`/`in` narrows each variant, and the `_ => throw` arm disappears unless you opt into a trailing `else raise`.

## What's next

- [Chapter 3 — Narrowing](03-narrowing.md) — flow rules analogous to `instanceof` / `is` narrowing.
- [Chapter 6 — Classes](06-classes.md) — `Data.define`, `Struct`, and value-folding.
- [Chapter 7 — RBS and `RBS::Extended`](07-rbs-and-extended.md) — `predicate-if-true` and boundary directives.

Sibling appendices: [TypeScript](appendix-typescript.md), [PHPStan](appendix-phpstan.md), [mypy](appendix-mypy.md), [Steep](appendix-steep.md), [TypeProf](appendix-typeprof.md), [Rust](appendix-rust.md), [Go](appendix-go.md), and [Elixir](appendix-elixir.md).
