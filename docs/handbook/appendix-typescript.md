# Appendix — Coming from TypeScript

If your reflex when you see a static type checker is "ah, like TypeScript," this appendix maps Rigor's vocabulary onto the TypeScript concepts you already know.

Both systems share the goal of catching bugs before runtime, while disagreeing on the path: TypeScript trades soundness for productivity (listing a sound type system as a non-goal) and reports unannotated parameters under `strict` (`noImplicitAny`, on by default since TypeScript 6.0); Rigor infers first and stays silent on anything it cannot prove wrong.

## The five-second pitch

| Question | TypeScript | Rigor |
| --- | --- | --- |
| Where do annotations live? | In source (`x: number`) | In `.rbs` files alongside `.rb` |
| Who writes them? | The author of the code | The author OR inference |
| What is the default? | `any` (`noImplicitAny` errors under `strict`) | Inferred precisely or `Dynamic[top]` |
| Identity of types | Structural | Nominal + structural facets |
| Cost of "I do not know yet" | A red squiggle until annotated | Silence — `Dynamic[top]` produces no diagnostic |
| When do diagnostics fire? | Whenever its checker finds a mismatch | Only when Rigor can **prove** the unsoundness |

## Type vocabulary mapping

| TypeScript form | Rigor form | Notes |
| --- | --- | --- |
| `string` | `String` | Display drops `Nominal[]`. |
| `number` | `Integer` / `Float` / `Numeric` | TS conflates int and float; Rigor splits per Ruby's runtime. |
| `boolean` | `bool` (`Constant<true> \| Constant<false>`) | Structurally a union of two constants. |
| `null` | `nil` (`Constant<nil>`) | Ruby has only `nil`; TS distinguishes `null` and `undefined`. |
| `undefined` | (no analogue) | An unset Ruby local raises `NameError`. |
| `any` | `Dynamic[top]` | The "be silent here" carrier. |
| `unknown` | `Top` | Refuses dispatch until narrowed; closer to `Top` than `Dynamic[top]`. |
| `never` | `Bot` | Empty type — unreachable branches, `raise`-only bodies. |
| `void` | `void` | Caller must not consume the value. |
| `T \| U` / `T & U` | `T \| U` / `Intersection[T, U]` | Refinements often replace intersections in Rigor. |
| `"hello"` / `42` | `Constant<"hello">` / `Constant<42>` | Constants fold automatically without `as const`. |
| `[number, string]` | `Tuple[Integer, String]` | Same per-position model. |
| `{ name: string; age: number }` | `HashShape{name: String, age: Integer}` | Ruby uses Symbol keys idiomatically. |
| `Array<T>` / `Record<K, V>` | `Array[T]` / `Hash[K, V]` | |
| `Readonly<T>` | `readonly_of[T]` (via [`rigor-typescript-utility-types`](../../plugins/rigor-typescript-utility-types)) | View-level read-only marker on `HashShape` (does not prove frozen). |
| `Partial<T>` / `Required<T>` | `partial_of[T]` / `required_of[T]` (same plugin) | Flips required-ness on `HashShape` (`Partial` does not widen values to `nil`). |
| `Pick<T, K>` / `Omit<T, K>` | `pick_of[T, K]` / `omit_of[T, K]` (same plugin) | Projects `HashShape` by key union or `Tuple` by integer index. |
| Conditional types `T extends U ? A : B` | (none in core; plugin `dynamic_return`) | Plugins can vary return types by argument shape. |
| `keyof T` | (none) | `HashShape` tracks keys internally, not as a type operator. |
| `T['k']` | `T[k]` indexed access | Supported on `HashShape` and `Tuple`. |
| Template literal types | `literal-string` carrier | "Provably built from literals" ([Chapter 2](02-everyday-types.md)). |

## Narrowing — the part that feels familiar

| TypeScript | Rigor |
| --- | --- |
| `if (x)` / `x !== null && x !== undefined` | `if x` — strips `false` / `nil` from the truthy edge |
| `typeof x === "string"` / `x instanceof Foo` | `x.is_a?(String)` / `x.is_a?(Foo)` |
| `x === null` | `x.nil?` (and `x == nil`) |
| `switch (x)` on literal/class union | `case x; when :foo` or `when String` |
| `function isFoo(x): x is Foo` | `%a{rigor:v1:predicate-if-true x is Foo}` directive |
| `as` cast / `x!` assertion | No in-source cast; use `nil?` / `is_a?` guard, `.rbs`, or `rigor-sorbet` ([Chapter 10](10-sorbet.md)) |
| `as const` | Constants fold automatically |

`case`/`when` narrows a union of literal symbols or unrefined built-in / RBS-declared classes (`rigor annotate` output):

```ruby
sym = rand < 0.5 ? :circle : :square  #=> :circle | :square
case sym                              #=> :circle | :square
when :circle                          #=> :circle
  a = sym                             #=> :circle
when :square                          #=> :square
  b = sym                             #=> :square
end                                   #=> :circle | :square
```

Narrowing a union of hash shapes by a literal discriminant key (`case x; in {kind: :foo}`, `case x[:kind]`, or `if x[:kind] == ...`) is not supported today, and no missing-arm exhaustiveness diagnostic is planned.

## "No annotations needed" and nullability

In TypeScript, `classify(n)` requires `: number` under `noImplicitAny`:

```typescript
function classify(n: number): "zero" | "positive" | "negative" {
  if (n === 0) return "zero";
  if (n > 0) return "positive";
  return "negative";
}
const result = classify(7); // "zero" | "positive" | "negative"
```

```ruby
def classify(n)
  return :zero     if n.zero?
  return :positive if n.positive?
  :negative
end

result = classify(7)          # Rigor: :negative | :positive
```

Rigor needs neither parameter nor return annotation, and at `classify(7)` drops `:zero` from the inferred union. When you do need to enforce a boundary, signatures live in `sig/<file>.rbs`.

Rigor's nil-narrowing is always on (like `strictNullChecks`): `T?` expands to `T | nil`, and `return 0 if s.nil?` narrows `s` to `String` on the following lines.

## What differs — and a migration vignette

- **TypeScript has**: conditional types (`T extends U ? A : B`), Turing-complete type-level computation, template-literal string transforms (`Uppercase<S>`), body-inferred returns on annotated functions, and mature IDE IntelliSense (`rigor lsp` is younger).
- **Rigor has**: first-class refinements (`non-empty-string`, `positive-int`, `Integer[1..9]`, `numeric-string`), pure-method constant folding (`"foo".upcase` → `Constant<"FOO">`), silent `Dynamic[top]`, and zero annotation tax.

Porting a generic TypeScript `pick` helper:

```typescript
function pick<K extends keyof T, T extends object>(obj: T, keys: K[]): Pick<T, K> {
  const out = {} as Pick<T, K>;
  for (const k of keys) { if (k in obj) out[k] = obj[k]; }
  return out;
}
```

```ruby
# lib/utils.rb
def pick(obj, keys)
  keys.each_with_object({}) { |k, out| out[k] = obj[k] if obj.key?(k) }
end
```

```rbs
# sig/utils.rbs
def pick: [K, V] (Hash[K, V] obj, Array[K] keys) -> Hash[K, V]
```

The RBS signature stays generic (`Hash[K, V]`); `rigor-typescript-utility-types` does not yet resolve `Pick[T, K]` when given method type variables.

## What's next

- [Chapter 2 — Everyday types](02-everyday-types.md) — refinement carriers.
- [Chapter 7 — RBS and `RBS::Extended`](07-rbs-and-extended.md) — custom type predicates.
- [Chapter 10 — Coexisting with Sorbet](10-sorbet.md) — `T.let`, `T.cast`, and `T.must`.

Sibling appendices: [PHPStan](appendix-phpstan.md), [mypy](appendix-mypy.md), [Steep](appendix-steep.md), [TypeProf](appendix-typeprof.md), [Java / C#](appendix-java-csharp.md), [Rust](appendix-rust.md), [Go](appendix-go.md), and [Elixir](appendix-elixir.md).
