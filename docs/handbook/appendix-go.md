# Appendix — Coming from Go

If your mental model of types was set by Go, this appendix maps Rigor's vocabulary onto what you already know. Go's *implicitly satisfied* interface is exactly how Rigor's structural typing works — the single most-misunderstood feature in Rigor ("where do I declare that this class implements the interface?") is the one a Go programmer already understands by reflex.

Go is small, compiled, and deliberately spare — no sum types, no inheritance, errors as values, zero values everywhere. Rigor adds the things Go leaves out (unions, refinements, literal types, nil-narrowing) and drops the compile gate itself.

## The five-second pitch

| Question | Go | Rigor |
| --- | --- | --- |
| Interface membership | Implicit — have the methods, satisfy the interface | Implicit — same structural rule |
| When does the checker run? | At compile time; nothing runs until it passes | After the fact, on code that already runs |
| The "I don't know" type | `interface{}` / `any` | `Dynamic[top]` — direct analogue |
| Where do annotations live? | In source; `:=` infers locals | In `.rbs` files; whole bodies inferred |
| Sum types | None — Go has no union types | First-class `T \| U` unions |
| Errors | Returned as values (`(T, error)`) | Raised; not tracked in the signature |

## Type vocabulary mapping

| Go | Rigor | Notes |
| --- | --- | --- |
| `int` / `int64` / `uint` | `Integer` | Ruby integers are arbitrary-precision; no width or signedness. |
| `float64` / `float32` | `Float` | `Numeric` is the common supertype. |
| `bool` | `bool` (`Constant<true> \| Constant<false>`) | Structurally a union of two constants. |
| `string` | `String` | |
| `byte` / `rune` | `Integer` | Ruby has no distinct byte/rune type. |
| `nil` | `nil` (`Constant<nil>`) | One `nil`; Go's typed-nil subtleties have no Ruby analogue. |
| `interface{}` / `any` | `Dynamic[top]` | The "be silent here" carrier — a direct match. |
| `error` | (no type — Ruby raises) | See [Errors as values vs raising](#errors-as-values-vs-raising). |
| `[]T` (slice) | `Array[T]` | |
| `[N]T` (array) | `Tuple[…]` or `Array[T]` | Fixed-length literals get `Tuple`; otherwise `Array[T]`. |
| `map[K]V` | `Hash[K, V]` | |
| `struct{ X int; Y int }` | `Point = Data.define(:x, :y)` | See [Structs ↔ `Data.define`](#structs--datadefine). |
| `interface{ Draw() string }` | RBS `interface` (structural) | The direct analogue — see below. |
| `*T` (pointer, nil-able) | `T?` (`T \| nil`) | A nil-able pointer narrows like `T?`. |
| `iota` const group | `Constant<…>` union | Go's enum idiom; Rigor uses a union of constants or symbols. |
| `[T any]` (generics) | RBS `[T]` type parameter | |
| (no sum types) | `T \| U` | Go has no unions at all; a Rigor addition. |
| (no literal types) | `Constant<42>` / `Constant<"hi">` | Inferred from ordinary values and pure calls. |

## Structural interfaces — the part you already know

In Go, a type satisfies an interface by *having its methods* — no `implements` keyword, no declaration of intent:

```go
type Drawable interface { Draw() string }

type Button struct{ /* … */ }
func (b Button) Draw() string { return "[button]" }
// Button satisfies Drawable. You never said so.
```

Rigor's RBS `interface` works the exact same way:

```rbs
interface _Drawable
  def draw: () -> String
end
```

Any Ruby object that responds to `draw` returning a `String` satisfies `_Drawable`. Rigor goes one step further than Go by inferring anonymous object *shapes* and capability roles even when no interface is declared ([structural-typing appendix](appendix-protocols-and-structural-typing.md)).

## Narrowing — type switch / assertion

| Go | Rigor |
| --- | --- |
| `if x != nil` | `if x` (strips `nil`), or `unless x.nil?` |
| `v, ok := x.(string)` (comma-ok) | `x.is_a?(String)` narrowing in an `if` |
| `switch v := x.(type) { case string: … }` | `case x; in String => v` |
| `x.(T)` (panicking assertion) | `is_a?` guard, or `T.cast` via `rigor-sorbet` ([Chapter 10](10-sorbet.md)) |
| user func returning `bool` | `%a{rigor:v1:predicate-if-true x is Foo}` directive |

Neither Go's type switch nor Rigor's `case` is exhaustive, though Rigor flags clauses that can *never* match via `flow.unreachable-clause`.

## Errors as values vs raising

Go's `(T, error)` idiom has no direct Rigor analogue because Ruby signals failure by *raising*, not returning:

```go
func parse(s string) (int, error) { return strconv.Atoi(s) }
```

```ruby
def parse(s)             # returns Integer, raises ArgumentError on bad input
  Integer(s)
end
```

Rigor does not track exceptions in the signature. If you want to keep Go's value-returning style, return a `Tuple` (`[:ok, value]` / `[:error, reason]`) and match with `case`/`in` — Rigor types the `Tuple` union precisely, though raising is idiomatic Ruby.

## nil, zero values, and absence

Go has zero values (`0`, `""`, `nil` for pointers). Ruby has no zero-value rule: an unset instance variable reads `nil`, while an unset *local* raises `NameError`. Go's nil-able `*T` maps onto Rigor's `T?`, narrowed by `unless x.nil?` just like `if p != nil`.

## Structs ↔ `Data.define`

A Go `struct` used as an immutable value maps onto Ruby's `Data.define` — value-equal, member-shaped, and frozen:

```go
type Point struct{ X, Y int }
p := Point{X: 1, Y: 2}
```

```ruby
Point = Data.define(:x, :y)
p = Point.new(1, 2)
assert_type("1", p.x)   # member value is folded, not just Integer
q = p.with(x: 9)                  # immutable update — returns a new Point
```

Unlike Go, Rigor folds member values (`p.x` is `1`, not merely `Integer`), and `Data.define` produces frozen values updated via `Data#with`. If you need Go's mutable struct, Ruby's `Struct` folds member reads when fold-safe and widens past aliasing ([Chapter 6](06-classes.md)).

## Sum types Go doesn't have

Go has **no union types**, forcing marker interfaces or `interface{}` + `default: panic`. Rigor has first-class `T | U` unions, and a closed set of variants is a union of `Data.define` types dispatched with `case`/`in`:

```ruby
Circle    = Data.define(:radius)
Rectangle = Data.define(:w, :h)

def area(s)             # s : Circle | Rectangle
  case s
  in Circle    then Math::PI * s.radius * s.radius
  in Rectangle then s.w * s.h
  end
end
```

## Refinements and generics

Go's `type Celsius float64` creates a nominally distinct type that Rigor flattens to `Float`. In exchange, Rigor adds value-level refinement carriers (`non-empty-string` from `unless s.empty?`, `positive-int` from `n > 0`, `Integer[1..9]` from range checks, `numeric-string`, `non-empty-array[T]`) that Go has to enforce at runtime.

RBS generics match Go 1.18+ for common container and method cases (`func Id[T any](x T) T` ↔ `def id: [T] (T) -> T`, `[T constraints.Ordered]` ↔ `[T < Comparable[T]]`).

## Severity and suppression

| Go | Rigor |
| --- | --- |
| `go vet` / linter severity | `severity_profile: lenient` / `balanced` / `strict` |
| `//nolint:rule` (golangci-lint) | `# rigor:disable <rule>` |
| file-level lint disable | `# rigor:disable-file all` |
| `go build` (the gate) | `rigor check lib` (the advisor) |

## What differs — and a migration vignette

- **Go has**: the compile gate, nominal defined types (`type Celsius float64`, which Rigor flattens to `Float`), goroutine/channel types, and zero values.
- **Rigor has**: first-class union types, literal types and pure-method constant folding, value-level refinements (`non-empty-string`, `positive-int`, `Integer[1..9]`) without runtime checks, inferred object shapes, and zero annotation tax beyond `:=`.

Porting a Go `Shape` interface and `strconv.ParseFloat` wrapper:

```go
type Shape interface{ Area() float64 }

type Circle struct{ Radius float64 }
func (c Circle) Area() float64 { return math.Pi * c.Radius * c.Radius }

func parseRadius(s string) (float64, error) { return strconv.ParseFloat(s, 64) }
```

```ruby
# lib/shape.rb
Circle = Data.define(:radius) do
  def area = Math::PI * radius * radius
end

def parse_radius(s) = Float(s)   # returns Float, raises on bad input
```

`Shape` needs no Ruby declaration (any object with `area` satisfies `_Shape`), `Circle` becomes an immutable `Data.define`, and `(float64, error)` becomes a `Float` return that raises.

## What's next

- [Protocols and structural typing](appendix-protocols-and-structural-typing.md) — RBS interfaces vs Go's implicit interfaces.
- [Chapter 3 — Narrowing](03-narrowing.md) — flow rules analogous to type switches and assertions.
- [Chapter 6 — Classes](06-classes.md) — `Data.define`, `Struct`, and value-folding.

Sibling appendices: [TypeScript](appendix-typescript.md), [PHPStan](appendix-phpstan.md), [mypy](appendix-mypy.md), [Steep](appendix-steep.md), [TypeProf](appendix-typeprof.md), [Java / C#](appendix-java-csharp.md), [Rust](appendix-rust.md), and [Elixir](appendix-elixir.md).
