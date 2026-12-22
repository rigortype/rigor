# Appendix — Coming from PHPStan

PHPStan is Rigor's closest spiritual peer in another language. Both stay silent on code the analyzer cannot characterise, lean on inference rather than mandatory annotations, and surface a curated catalogue of high-confidence diagnostics. Many of Rigor's design choices — config-file shape, baseline diffing, severity profiles, and `assert` directives — were directly informed by PHPStan.

## The five-second pitch

| Question | PHPStan | Rigor |
| --- | --- | --- |
| Where do annotations live? | PHPDoc `/** ... */` blocks | `.rbs` files alongside `.rb` |
| Default behaviour | Inference, fall back silent | Inference, fall back silent |
| "Levels" | 0 – 10 (numeric) | `lenient` / `balanced` / `strict` (named) |
| Per-rule control | `ignoreErrors:` regex, level demotion | `disable:`, `severity_overrides:` |
| Baseline | `phpstan-baseline.neon` | `.rigor-baseline.yml` / `rigor diff` |
| Stub format | PHP stub files | RBS files |
| Custom narrowing | Type-Specifying Extensions | Plugins ([Chapter 9](09-plugins.md)) |
| Custom return shape | Dynamic Return Type Extensions | Plugin `dynamic_return` |

## Type vocabulary mapping

PHPStan and Rigor share nearly the same refinement vocabulary:

| PHPStan PHPDoc | Rigor representation | Notes |
| --- | --- | --- |
| `string` / `int` / `float` | `String` / `Integer` / `Float` | |
| `bool` / `null` | `bool` / `Constant<nil>` | |
| `mixed` / `never` / `void` | `Top` / `Bot` / `void` | |
| `array<T>` / `array<K, V>` | `Array[T]` / `Hash[K, V]` | Ruby splits by container kind. |
| `array{name: string, age: int}` | `HashShape{name: String, age: Integer}` | Same per-key model. |
| `array{0: int, 1: string}` | `Tuple[Integer, String]` | Same per-position model. |
| `non-empty-string` / `non-falsy-string` | `non-empty-string` | Rigor does not split falsy-but-nonempty. |
| `numeric-string` / `lowercase-string` | `numeric-string` / `lowercase-string` | Identical. |
| `literal-string` | `literal-string` | Provably from source literals (composes through interpolation). |
| `class-string` | `Singleton[T]` | Equivalent shape. |
| `int<1, 9>` | `Integer[1..9]` | Ruby range syntax (`Integer[1..]`, `Integer[..9]`). |
| `positive-int` / `negative-int` / `non-zero-int` | `positive-int` / `negative-int` / `non-zero-int` | Identical. |
| `non-empty-array<T>` / `non-empty-list<T>` | `non-empty-array[T]` | Ruby has no list/dict split. |
| `T \| U` / `T & U` | `T \| U` / `Intersection[T, U]` | |
| `'hello'` / `42` | `Constant<"hello">` / `Constant<42>` | |

## The `@phpstan-assert` family

PHPStan's assertion-narrowing PHPDoc tags map directly onto Rigor's `RBS::Extended` directives ([Chapter 7](07-rbs-and-extended.md); reference at [manual — RBS::Extended annotations](../manual/16-rbs-extended-annotations.md)):

| PHPStan PHPDoc | Rigor RBS::Extended | Effect |
| --- | --- | --- |
| `@phpstan-assert T $x` | `%a{rigor:v1:assert x is T}` | After return, caller's `x` is `T`. |
| `@phpstan-assert-if-true T $x` | `%a{rigor:v1:predicate-if-true x is T}` | Truthy return narrows `x` to `T`. |
| `@phpstan-assert-if-false T $x` | `%a{rigor:v1:predicate-if-false x is T}` | Falsey return narrows `x` to `T`. |
| `@phpstan-assert !T $x` | `%a{rigor:v1:assert x is ~T}` | After return, `x` is **not** `T`. |
| `@phpstan-self-out T` | `%a{rigor:v1:assert self is T}` | `self` narrows in caller scope. |
| `@phpstan-impure` | (no analogue) | Rigor tracks purity internally per built-in. |

## Type-Specifying Extensions ↔ Plugins

Call-shape-recognised narrowing and return types map onto Rigor's plugin hooks ([Chapter 9](09-plugins.md)):

| PHPStan extension type | Rigor analogue |
| --- | --- |
| `MethodTypeSpecifyingExtension` | `narrowing_facts` emitting `Fact(target_kind: :parameter)` |
| `StaticMethodTypeSpecifyingExtension` | Same, with `Fact(target_kind: :receiver-class)` |
| `FunctionTypeSpecifyingExtension` | Same, with `Fact(target_kind: :argument)` |
| `DynamicMethodReturnTypeExtension` | `dynamic_return(methods:) { |call_node, scope, ...| ... }` |

The `rigor-sorbet` adapter ([Chapter 10](10-sorbet.md)) is a worked example, recognising `T.must`, `T.cast`, `T.bind`, and `T.assert_type!` by call shape.

## Configuration, stubs, and levels

| PHPStan (`phpstan.neon` / `.dist`) | Rigor (`.rigor.yml` / `.rigor.dist.yml`) |
| --- | --- |
| `paths:` / `excludePaths:` / `includes:` | `paths:` / `exclude:` / `includes:` (explicit include required for `.dist`) |
| `level:` (0–2 / 3–6 / 7–10) | `severity_profile:` (`lenient` / `balanced` / `strict`) |
| `ignoreErrors:` | `disable:` (project) / `# rigor:disable-file <rule>` |
| `phpstan-baseline.neon` (`--generate-baseline`) | `.rigor-baseline.yml` (`rigor baseline generate`) or `rigor diff` |
| `*.stub` + PHPDoc | `sig/*.rbs` + `rbs_collection.lock.yaml` + `RBS::Extended` |

Like PHPStan, Rigor keeps production methods clean when stubs live in `sig/` (though `RBS::Inline` offers an in-file option). [Manual — Baselines](../manual/06-baseline.md) covers both managed baselines and ad-hoc `rigor diff`.

## What differs — and a migration vignette

- **PHPStan has**: mature generics across stub libraries, `@phpstan-impure` (Rigor tracks purity internally in `data/builtins/ruby_core/`), custom AST `Rule` classes, and `treatPhpDocTypesAsCertain` (Rigor always trusts RBS).
- **Rigor has**: aggressive constant folding through pure built-in methods, out-of-the-box narrowing on Ruby predicates (`empty?`, `zero?`, `positive?`), `literal-string` propagation through string interpolation, and a concurrent Sorbet-input adapter.

Porting a PHPStan-annotated class:

```php
class Slug {
    /**
     * @phpstan-param non-empty-string $name
     * @phpstan-return non-empty-lowercase-string
     */
    public function normalise(string $name): string {
        return strtolower(preg_replace('/\s+/', '-', $name));
    }

    /** @phpstan-assert non-empty-string $value */
    public function assertNotEmpty(string $value): void {
        if ($value === '') throw new InvalidArgumentException();
    }
}
```

```ruby
# lib/slug.rb
class Slug
  def normalise(name)        = name.downcase.gsub(/\s+/, "-")
  def assert_not_empty(val)  = (raise ArgumentError if val.empty?)
end
```

```rbs
# sig/slug.rbs
class Slug
  %a{rigor:v1:param: name is non-empty-string}
  %a{rigor:v1:return: non-empty-lowercase-string}
  def normalise: (String name) -> String

  %a{rigor:v1:assert val is non-empty-string}
  def assert_not_empty: (String val) -> void
end
```

## What's next

- [Chapter 7 — RBS and `RBS::Extended`](07-rbs-and-extended.md) — directive grammar ([manual — RBS::Extended annotations](../manual/16-rbs-extended-annotations.md)).
- [Chapter 8 — Understanding errors](08-understanding-errors.md) — diagnostics, profiles, and [baselines](../manual/06-baseline.md).
- [Chapter 9 — Plugins](09-plugins.md) — Type-Specifying / Dynamic-Return analogues.

Sibling appendices: [TypeScript](appendix-typescript.md), [mypy](appendix-mypy.md), [Steep](appendix-steep.md), [TypeProf](appendix-typeprof.md), [Java / C#](appendix-java-csharp.md), [Rust](appendix-rust.md), [Go](appendix-go.md), and [Elixir](appendix-elixir.md).
