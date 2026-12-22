# Appendix — Coming from Elixir

If your mental model of types was set by Elixir — Dialyzer's success typing, `@spec` / `@type`, and the set-theoretic gradual types rolling into the language — this appendix maps Rigor's vocabulary onto it. Of every page in this series, Elixir's *philosophy* matches Rigor most closely: both are dynamic languages adding types gradually, and both refuse to cry wolf. Rigor's clause-reachability rule (`flow.unreachable-clause`) was directly inspired by Elixir's work on detecting impossible `case` clauses.

## The five-second pitch

| Question | Elixir | Rigor |
| --- | --- | --- |
| Origin | Dynamic; types added gradually | Dynamic; types added gradually |
| Soundness stance | Success typing — flag only provable failures | No-false-positives — silent unless it can prove the error |
| Where do annotations live? | `@spec` / `@type` in source | `.rbs` files alongside `.rb` |
| The "I don't know" type | `dynamic()` / `term()` | `Dynamic[top]` / `Top` |
| Narrowing engine | Pattern matching + guards | Pattern matching + guards + predicate methods |
| Type algebra | Set-theoretic (union / intersection / negation) | Union + type operators (`~T`, `T - U`) |

## Type vocabulary mapping

| Elixir | Rigor | Notes |
| --- | --- | --- |
| `integer()` | `Integer` | Both arbitrary-precision. |
| `float()` | `Float` | `Numeric` is the common supertype. |
| `boolean()` (`true \| false`) | `bool` (`Constant<true> \| Constant<false>`) | Union of two constants in both systems. |
| `:foo` (atom) | `Constant<:foo>` (Symbol) | Singleton type in both systems. |
| `nil` | `nil` (`Constant<nil>`) | Both falsy. |
| `binary()` / `String.t()` | `String` | |
| `term()` / `any()` | `Top` / `Dynamic[top]` | `Top` for "anything"; `Dynamic[top]` for the gradual hatch. |
| `none()` | `Bot` | Empty type — no inhabitants. |
| `[t]` (list) | `Array[T]` | |
| `{a, b}` (tuple) | `Tuple[A, B]` | Same per-position model. |
| `%{optional(k) => v}` (map) | `Hash[K, V]` | |
| `%{a: t}` (map with known keys) | `HashShape{a: T}` | Closed shape with known keys. |
| `%User{}` (struct) | `User = Data.define(...)` | Named, member-shaped value. |
| `[key: t]` (keyword list) | `Hash[Symbol, T]` or `Array[Tuple]` | Ruby's keyword-ish data is a `Hash`. |
| `t \| u` (set-theoretic union) | `T \| U` | Same display; same idea. |
| `dynamic()` | `Dynamic[top]` | The "be silent here" gradual carrier. |
| `(integer() -> binary())` | `^(Integer) -> String` | RBS proc syntax. |

## Pattern matching & guards ↔ narrowing

Ruby borrowed pattern matching in a shape close to Elixir's — including the pin operator `^` — and Rigor's narrowing engine is built around it:

| Elixir | Rigor |
| --- | --- |
| `case x do {:ok, v} -> … end` | `case x; in [:ok, v] then …` |
| function-head `def f(%Circle{} = c)` | `case x; in Circle => c` (Ruby has no multi-clause heads) |
| guard `when is_integer(x)` | `if x.is_a?(Integer)`, or `in Integer` |
| guard `when x > 0` | `n > 0` narrows to `positive-int` |
| `^pinned` in a pattern | `^pinned` pin in `case`/`in` |
| `with {:ok, a} <- step1(), … do` | chained `case`/`in`, or guard clauses with early return |

Elixir dispatches across multiple function heads; Ruby folds those clauses into one `case`/`in` inside a single method body. Rigor's `flow.unreachable-clause` flags any `in` clause whose subject was already narrowed to `Bot` by earlier arms.

## Set-theoretic types & gradual `dynamic()`

Both systems share a set-theoretic union-of-values model (`T | U`, `Intersection[T, U]`, `~T`, `T - U`) and a gradual `dynamic()` / `Dynamic[top]` boundary where the checker steps back rather than guess. Where Elixir goes further is letting you *author* intersections and negations as ordinary `@type` expressions; Rigor uses `~T` and `T - U` internally and in directives, keeping `.rbs` simpler.

## Tagged tuples and atoms ↔ symbols

Elixir's `{:ok, value}` / `{:error, reason}` pattern translates verbatim to Ruby arrays and `case`/`in` (though Ruby also raises on error paths), and Ruby symbols fold to `Constant<:ok>` singleton types just like Elixir atoms:

```elixir
case Integer.parse(s) do
  {n, ""} -> {:ok, n}
  _       -> {:error, :invalid}
end
```

```ruby
def parse(s)
  n = Integer(s, exception: false)
  n ? [:ok, n] : [:error, :invalid]
end

status = :ok
assert_type(":ok", status)

# a discriminated union over atoms/symbols:
def describe(s)         # s : Constant<:ok> | Constant<:error>
  case s
  in :ok    then "fine"
  in :error then "broken"
  end
end
```

## Protocols & behaviours

- **Behaviours** (`@callback` / `@behaviour`) and **Protocols** (`defprotocol` / `defimpl`) both require explicit declarations on the Elixir side.
- **Rigor's RBS `interface`** is **structural**: any object responding to the right methods satisfies it with no `@behaviour` or `defimpl` declaration ([structural-typing appendix](appendix-protocols-and-structural-typing.md)).

## Refinements, severity, and suppression

Elixir guards like `when x > 0` constrain a clause; Rigor turns the same guard (`unless n <= 0`, `unless s.empty?`, `x in 1..9`) into named refinement carriers (`positive-int`, `non-empty-string`, `Integer[1..9]`) that flow onward.

| Elixir | Rigor |
| --- | --- |
| Dialyzer warning selection | `severity_profile: lenient` / `balanced` / `strict` |
| `@dialyzer {:nowarn_function, …}` | `# rigor:disable <rule>` |
| module-level Dialyzer skip | `# rigor:disable-file all` |
| `mix dialyzer` (advisory) | `rigor check lib` (advisory) |

## What differs — and a migration vignette

- **Elixir has**: authored `@type` intersections/negations, multi-clause function heads, pervasive `=` pattern matching, BEAM process types, and immutability by default.
- **Rigor has**: pure-method constant folding (`"foo".upcase` → `Constant<"FOO">`), named refinement carriers (`non-empty-string`, `positive-int`, `Integer[1..9]`), inferred structural shapes, and zero annotation tax.

Porting multi-clause function heads and a tagged-tuple parser:

```elixir
defmodule Shape do
  def area(%{kind: :circle, radius: r}),    do: :math.pi() * r * r
  def area(%{kind: :rectangle, w: w, h: h}), do: w * h
end
```

```ruby
# lib/shape.rb
def area(shape)
  case shape
  in {kind: :circle, radius:}   then Math::PI * radius * radius
  in {kind: :rectangle, w:, h:} then w * h
  end
end

def parse_radius(s)
  r = Float(s, exception: false)
  r ? [:ok, r] : [:error, :invalid]
end
```

Multiple heads fold into `case`/`in` with hash-key binding (`in {radius:}`), atom keys become `Constant<:circle>` symbols, and `flow.unreachable-clause` flags duplicate arms.

## What's next

- [Chapter 3 — Narrowing](03-narrowing.md) — flow rules analogous to guards and pattern matching.
- [Chapter 7 — RBS and `RBS::Extended`](07-rbs-and-extended.md) — `predicate-if-true` for custom guards.
- [Protocols and structural typing](appendix-protocols-and-structural-typing.md) — behaviours and protocols vs RBS interfaces.

Sibling appendices: [TypeScript](appendix-typescript.md), [PHPStan](appendix-phpstan.md), [mypy](appendix-mypy.md), [Steep](appendix-steep.md), [TypeProf](appendix-typeprof.md), [Java / C#](appendix-java-csharp.md), [Rust](appendix-rust.md), and [Go](appendix-go.md).
