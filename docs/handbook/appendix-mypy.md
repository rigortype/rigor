# Appendix — Coming from mypy / Pyright

If your static-typing baseline is Python's mypy or Pyright, this appendix maps the vocabulary onto Rigor's. Both ecosystems share gradual typing, an advisory "do not break the runtime" stance, and separate type-stub files (`.pyi` / `.rbs`), while differing on where annotations live and how aggressively they infer.

## The five-second pitch

| Question | mypy / Pyright | Rigor |
| --- | --- | --- |
| Where do annotations live? | In source (`def f(x: int) -> str:`) | In `.rbs` files alongside `.rb` |
| Stub format | `.pyi` files (`typeshed`) | `.rbs` files (`rbs_collection`) |
| Default for unannotated code | `Any` (mypy) / inferred (Pyright) | Inferred precisely or `Dynamic[top]` |
| Strict mode | `--strict` (mypy) / `strict: true` (Pyright) | `severity_profile: strict` |
| Suppression | `# type: ignore[error-code]` | `# rigor:disable <rule>` |
| Identity of types | Nominal + structural (`Protocol`) | Nominal + structural facets |
| Narrowing | Flow-sensitive, `TypeGuard` / `TypeIs` | Flow-sensitive, predicates + `RBS::Extended` |

## Type vocabulary mapping

| Python typing | Rigor representation | Notes |
| --- | --- | --- |
| `int` | `Integer` | |
| `float` | `Float` | |
| `bool` | `bool` (`Constant<true> \| Constant<false>`) | |
| `str` / `bytes` | `String` | Ruby has no separate `bytes` type. |
| `None` | `Constant<nil>` | `nil` is Ruby's sole no-value. |
| `Any` | `Dynamic[top]` | "Stay silent" carrier. |
| `object` | `Object` (or `Top`) | `Top` is Rigor's universal supertype. |
| `Never` / `NoReturn` | `Bot` | Empty type. |
| `Optional[T]` / `T \| None` | `T?` (`T \| nil`) | |
| `Union[A, B]` / `A \| B` | `A \| B` | Same display. |
| `Literal[42]` / `Literal["foo"]` | `Constant<42>` / `Constant<"foo">` | Direct match. |
| `LiteralString` (PEP 675) | `literal-string` | Provably built from source literals; composes through interpolation. |
| `Final[T]` | (no analogue) | Rigor does not yet track immutability. |
| `tuple[int, str]` | `Tuple[Integer, String]` | Same per-position model. |
| `list[T]` / `dict[K, V]` / `set[T]` | `Array[T]` / `Hash[K, V]` / `Set[T]` | |
| `TypedDict` / `NotRequired[T]` | `HashShape{...}` with optional keys | |
| `Callable[[int], str]` | `^(Integer) -> String` | RBS proc/block syntax. |
| `TypeVar('T')` / `Generic[T]` | RBS `[T]` / `class Foo[T]` | |
| `Protocol` (PEP 544) | RBS `interface _Foo` | Structural typing (no `runtime_checkable`). |
| `Self` / `ClassVar[T]` | RBS `self` / `self.@var` | |
| `Annotated[T, "tag"]` | `RBS::Extended` `%a{...}` | Attach metadata to a type. |

## Narrowing — the part that feels familiar

| Python | Rigor |
| --- | --- |
| `if x:` | `if x` — strips `false` / `nil` from truthy edge |
| `if x is None:` / `is not None:` | `if x.nil?` / `unless x.nil?` |
| `isinstance(x, int)` | `x.is_a?(Integer)` |
| `match x: case ...` (PEP 634) | `case x; in ...` |
| `TypeGuard[T]` (PEP 647, one-sided) | `%a{rigor:v1:predicate-if-true x is T}` directive |
| `TypeIs[T]` (PEP 742, two-sided) | Same directive — Rigor narrows truthy (`x is T`) and falsey (`x is ~T`) by default |
| `cast(int, x)` | `T.cast(x, Integer)` via `rigor-sorbet`, or `param:` directive |

## Stubs ↔ RBS

Python's `.pyi` files and Rigor's `.rbs` files declare types for unannotated libraries (`typeshed` ↔ `rbs_collection`, `mypy_path` ↔ `signature_paths:`). Likewise, `reveal_type(x)` and Rigor's `dump_type(x)` / `assert_type("...", x)` are the same probe with different names — both emit the inferred type as a diagnostic and are no-ops at runtime.

## Pyright and "no annotations needed"

Pyright is closer to Rigor in spirit than mypy: both walk unannotated bodies and infer return types aggressively, whereas mypy's `--disallow-untyped-defs` assumes annotations everywhere. Rigor never demands annotations — `classify(n)` with no `.rbs` infers `Constant<:zero> | Constant<:positive> | Constant<:negative>` directly:

```python
def classify(n: int) -> Literal["zero", "positive", "negative"]:
    if n == 0: return "zero"
    if n > 0:  return "positive"
    return "negative"
```

```ruby
def classify(n)
  return :zero     if n.zero?
  return :positive if n.positive?
  :negative
end
```

When you want to enforce a boundary or trigger `def.return-type-mismatch`, signatures live in `sig/<file>.rbs`, never in `.rb`.

| Pyright / mypy | Rigor |
| --- | --- |
| `--strict` / `strict: true` | `severity_profile: strict` |
| `--strict-optional` / `--check-untyped-defs` | Always-on in Rigor |
| `--disallow-untyped-defs` | (no analogue — annotations never demanded) |
| `# type: ignore[code]` / `# pyright: ignore[code]` | `# rigor:disable <rule>` |
| `# mypy: ignore-errors` | `# rigor:disable-file all` |
| `mypy.ini` / `pyproject.toml` | `.rigor.yml` / `.rigor.dist.yml` |
| `T = TypeVar('T', bound=Comparable)` | `[T < Comparable]` (`ParamSpec` / `TypeVarTuple` have no analogue) |

## Protocols ↔ RBS interfaces

Python's `Protocol` (PEP 544) maps onto RBS `interface`:

```python
class SupportsClose(Protocol):
    def close(self) -> None: ...
```

```rbs
interface _SupportsClose
  def close: () -> void
end
```

Neither requires explicit inheritance, though Rigor's check is narrower than mypy / Pyright:
- It compares method names, not signatures (`close` taking two arguments still satisfies `_SupportsClose`).
- The argument's class must be declared in RBS (`rigor sig-gen --write` adds it), and it reports only where calling the method directly would report `call.undefined-method`.
- It applies only to project-defined `sig/` interfaces (not single-overload core interfaces like `_ToStr`) and stays silent if another overload accepts the argument's class.

Note: in Rigor, **protocol** does *not* mean structural typing — it is reserved for plugin-declared, path-scoped behavioural contracts ([Protocols and structural typing](appendix-protocols-and-structural-typing.md)).

## What differs — and a migration vignette

- **mypy / Pyright have**: `TypeVar(..., covariant=True)` authoring, `Final` immutability tracking, pattern-based `@overload` resolution, decorator-aware transforms, and `Coroutine` async typing.
- **Rigor has**: pure-method constant folding, built-in refinement carriers (`non-empty-string`, `positive-int`, `Integer[1..9]`, `numeric-string`), silent `Dynamic[top]` without config flags, and plugin `dynamic_return` hooks.

Porting a mypy-tightened Python module:

```python
def shout(s: str) -> str:
    assert s, "expected non-empty"
    return s.upper()
```

```ruby
# lib/text_utils.rb
def shout(s)
  raise ArgumentError if s.empty?
  s.upcase
end
```

```rbs
# sig/text_utils.rbs
%a{rigor:v1:param: s is non-empty-string}
def shout: (String s) -> non-empty-string
```

`s.empty?` is a built-in refinement narrower, so `shout` needs no `assert s`.

## What's next

- [Chapter 2 — Everyday types](02-everyday-types.md) — refinement carriers.
- [Chapter 3 — Narrowing](03-narrowing.md) — flow-sensitive rules.
- [Chapter 7 — RBS and `RBS::Extended`](07-rbs-and-extended.md) — `predicate-if-true` (`TypeGuard` / `TypeIs` analogue).

Sibling appendices: [TypeScript](appendix-typescript.md), [PHPStan](appendix-phpstan.md), [Steep](appendix-steep.md), [TypeProf](appendix-typeprof.md), [Java / C#](appendix-java-csharp.md), [Rust](appendix-rust.md), [Go](appendix-go.md), and [Elixir](appendix-elixir.md).
