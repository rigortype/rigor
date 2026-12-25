# Lightweight HKT (JSON.parse and friends)

`JSON.parse(str)` returns "some JSON value": `nil`, a bool, a number, a string, an array of JSON values, or a hash of JSON values. RBS describes that as `untyped` because there is no way to spell a recursive sum type without quantifying over a type constructor. Most type checkers shrug and let `JSON.parse(str)` fade into `Dynamic[top]`.

Rigor models it precisely:

```ruby
parsed = JSON.parse('{"name": "Alice"}')
assert_type(
  "Array[json::value[String]] | Float | " \
  "Hash[String, json::value[String]] | Integer | " \
  "String | false | nil | true",
  parsed)
```

The mechanism behind this — and the one that lets you wire the same shape for your own `.rbs` overlay — is **Lightweight HKT**, Rigor's defunctionalised encoding of higher-kinded types. Most readers only need the first two sections: what the carrier looks like and which stdlib methods are wired out of the box.

## The five-second pitch

| Concept | Rigor spelling | Where you see it |
| --- | --- | --- |
| Type-constructor tag | Namespaced URI (`json::value`, `my_app::box`) | `%a{rigor:v1:hkt_register: uri=…}` directive |
| Type-level definition | `%a{rigor:v1:hkt_define: uri=… params=… body=…}` | `.rbs` overlay file |
| Unfolded result | `json::value[String]` inside `Array[...]` / `Hash[...]` | Inferred type in `rigor check` |

## What's bundled today

Rigor ships two HKT registrations out of the box. The main one is **`json::value[K]`**, the recursive JSON-value sum:

```rbs
# Registration — names the tag, declares its arity, variance,
# and erasure bound (used when reduction stops).
uri=json::value arity=1 variance=out bound=untyped

# Definition — parameterised on K (the hash key type).
# Self-referential `App[json::value, K]` arms are unfolded lazily.
params=K body=
  nil | true | false | Integer | Float | String
  | Array[App[json::value, K]]
  | Hash[K, App[json::value, K]]
```

Nine stdlib methods route through this:

- `JSON.parse` / `JSON.parse!` / `JSON.load` / `JSON.load_file` / `JSON.load_file!`
- `YAML.safe_load` / `YAML.safe_load_file`
- `Psych.safe_load` / `Psych.safe_load_file`

Even though upstream RBS declares `JSON.parse: (string, ?options) -> untyped`, Rigor returns the reduced union. `YAML.load` / `YAML.unsafe_load` deliberately stay out — they can return any Ruby object and have no useful envelope.

The second bundled registration, **`csv::parsed[K]`**, models `CSV.parse` / `CSV.read` as `Array[Array[K | nil]]` (the no-headers shape). A call that writes `headers:` as `true`, a symbol, a string or an array literal reads as `CSV::Table[CSV::Row]` (`CSV::Row` for `CSV.parse_line`), and a call whose `headers:` cannot be read from its source answers `Dynamic`; the exact rule is in [`rbs-extended.md`](../type-specification/rbs-extended.md). `CSV.foreach` (which yields rather than returns) falls through to the upstream RBS type.

## Call-site discrimination

The bundled overrides inspect literal options at the call site:

### `symbolize_names: true` swaps `K`

```ruby
JSON.parse(str)
# parsed: ... | Hash[String, json::value[String]] | ...

JSON.parse(str, symbolize_names: true)
# parsed: ... | Hash[Symbol, json::value[Symbol]] | ...
```

When the second argument is a hash literal containing `symbolize_names: true`, `K` switches from `String` to `Symbol`. A non-literal option (e.g. `symbolize_names: flag`) stays on the default `String` branch.

### `permitted_classes:` unions extra arms

```ruby
require "date"
parsed = YAML.safe_load(str, permitted_classes: [Date])
# parsed: ... | Date | ...
```

When `permitted_classes:` is a literal array of class objects (such as `[Date, Symbol]`), Rigor adds those classes to the resulting union. Non-literal values are ignored so Rigor never invents classes it cannot statically see.

## Authoring your own overlay

You can register your own HKT URIs in a `.rbs` file under your `signature_paths:`. Attach the annotations to a class or module declaration (as required by RBS syntax):

```rbs
%a{rigor:v1:hkt_register: uri=my_app::box arity=1 variance=out bound=untyped}
%a{rigor:v1:hkt_define: uri=my_app::box params=K body=K | nil}
class MyAppBoxOverlay
end
```

Rules to keep in mind:

- **URIs must be namespaced** (`<author>::<name>`) to prevent collisions across overlays.
- **Payloads use space-separated `key=value` pairs.** RBS's `%a{...}` syntax rejects quotes, so JSON payloads will not parse.
- **`body=` consumes everything to the end** of the payload, so spaces, `|`, and `[]` need no escaping.
- **`params=` is a comma-separated list** of uppercase identifiers (`params=K` or `params=T,E`).
- **`bound=` accepts `untyped` (default) or a bare class name.**

Rigor scans loaded `.rbs` files for these annotations and merges them on top of the bundled builtins (last-write-wins on URI collisions, so an overlay can override `json::value` if needed).

## The body grammar

| Form | Example | Meaning |
| --- | --- | --- |
| Atom | `nil` / `true` / `false` / `bool` / `untyped` | Constants and `Dynamic[top]` |
| Nominal class | `Integer` / `String` / `Foo::Bar` / `::String` | Class instance type |
| Param reference | `K`, `T`, `E` (when in `params`) | Substituted at reduction time |
| Parameterised nominal | `Array[K]`, `Hash[K, V]` | Generic class application |
| HKT application | `App[json::value, K]` | Recursive or nested HKT application, reduced lazily |
| Union | `A \| B \| C` | Union of arms |
| Conditional | `(K <: String ? Integer : Float)` | Branches on a type test |

An uppercase name in `params` is treated as a parameter reference unless followed by `::` or `[`, in which case it is treated as a class name (`K` is a parameter, `K[X]` is class `K` applied to `X`).

### Conditional types

Conditional types let a body branch on a bound type:

```rbs
%a{rigor:v1:hkt_define: uri=my_app::result params=K body=
  (K <: String ? Integer : Float)
}
```

Three test operators are supported:

| Test | Example | Meaning |
| --- | --- | --- |
| `<:` (subtype) | `K <: String` | True when `K` is a subtype of `String` |
| `==` (structural equality) | `K == :symbol` | True when `K` equals the right side |
| `in [...]` (membership) | `K in [String, Symbol]` | True when `K` equals any listed option |

The reducer uses a **trinary verdict**: proven true reduces the `then` branch, proven false reduces the `else` branch, and undecided (e.g. `Dynamic[top]`) unions both branches conservatively. Branches accept unions and nested conditionals:

```rbs
%a{rigor:v1:hkt_define: uri=my_app::numeric params=E body=
  (E <: Integer ? Integer
    : (E <: Float ? Float
      : (E <: String ? Integer | Float | nil
        : untyped)))
}
```

Test sides must be single arms (wrap unions in another `App[...]` if needed).

## Lazy "tying-the-knot" reduction

`json::value`'s body contains `Array[App[json::value, K]]` — a self-reference. To avoid infinite loops, Rigor tracks an in-progress stack of `(uri, args)` pairs. When it encounters an `App[...]` already on the stack, it leaves the `json::value[...]` carrier intact instead of unfolding further:

```text
Union[ nil, true, false, Integer, Float, String,
       Array[ json::value[String] ],
       Hash[ String, json::value[String] ] ]
```

Downstream checks treat an unexpanded `json::value[...]` carrier via its `bound` (default `Dynamic[top]`). A step budget (default 64 steps per call site) bounds runaway expansion, falling back to `bound` if exhausted.

## What it doesn't do (yet)

- **Pattern-matching with binder extraction** (`E <: [:if, _, A, B] ? ...`) — conditionals test yes/no/maybe without binding new type variables from the pattern.
- **Multi-arg non-recursive containers** (`Result[T, E]` / `Maybe[T]`) — sealed-union container shapes are not yet supported.
- **Sugar syntax** — `%a{rigor:v1:hkt_register / hkt_define}` is the only syntax today; there is no recursive `type` alias shorthand yet.
- **Plugin-side registration** — only Rigor-bundled registrations and user `.rbs` overlays populate the registry.

## What's next

- [Chapter 2 — Everyday types](02-everyday-types.md) for the carrier zoo the reducer outputs.
- [Chapter 7 — RBS and `RBS::Extended`](07-rbs-and-extended.md) for the broader `%a{rigor:v1:...}` annotation grammar.
- [Appendix — Connections to type theory](appendix-type-theory.md) for why Rigor uses lightweight HKT rather than full higher-kinded inference.
