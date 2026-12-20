# Imported Built-In Types

Rigor imports type ideas from PHPStan, TypeScript, and Python typing only when they have a clear Ruby meaning. Foreign syntax is not preserved for compatibility by default.

This document defines the reserved built-in **names** Rigor uses for refinements and type functions. The internal forms backing these names are catalogued in [rigor-extensions.md](rigor-extensions.md). Operator forms (`~T`, `T - U`, `key_of[T]`, …) are in [type-operators.md](type-operators.md).

These names are authored in `.rbs` as comment extensions (`%a{rigor:v1:…}`) and parsed by [`lib/rigor/builtins/imported_refinements.rb`](../../lib/rigor/builtins/imported_refinements.rb). Extending the grammar means editing that parser and the rows here in the same commit.

## Naming rules

- Reserved built-in **refinement** names use `kebab-case`, such as `non-empty-string`, `positive-int`, and `non-empty-array[T]`.
- Refinement names describe a refined Ruby value domain and are parsed as Rigor-reserved type names, not as Ruby constants or RBS aliases.
- The `-` character is intentional: it is not valid in Ruby constants or RBS alias names, so names such as `non-empty-string` are visually and syntactically marked as Rigor built-ins.
- Rigor MUST NOT add `lower_snake` aliases for refinement names, such as `non_empty_string`. Those names remain available for ordinary RBS type aliases.
- Parameterized **type functions** and type-level operations use `lower_snake` names with square-bracket arguments, such as `key_of[T]`.
- Type functions compute, project, or transform another type or literal set rather than naming a refined value domain directly.
- Type functions avoid `-` because `-` is also the difference operator in Rigor's type syntax; `int_mask[1, 2, 4]` is less ambiguous than `int-mask[1, 2, 4]`.
- Compatibility aliases MUST NOT be accepted unless they solve a concrete migration or readability problem.
- RBS names remain canonical when they already express the concept. `bot` is the bottom type; `never`, `noreturn`, `never-return`, `never-returns`, `no-return`, `Never`, and `NoReturn` MUST NOT be added as initial aliases.
- Bounded numeric ranges are spelled as the class followed by a Ruby range literal in square brackets, `Integer[1..10]`, and denote exactly the values that literal covers: `Integer[R]` is `{ x | x.is_a?(Integer) && R.cover?(x) }` ([ADR-109](../adr/109-ruby-native-range-notation.md)). Every Ruby spelling of the literal is accepted (`1..10`, `1...10`, `1..`, `..10`, `nil..nil`); an exclusive end canonicalises to the closed form (`Integer[1...10]` displays as `Integer[1..9]`), the unbounded range displays as `Integer`, and an empty range (`Integer[5..1]`, `Integer[1...1]`) MUST decline as an unresolvable payload rather than resolve to `bot`. The form is parsed through `Builtins::ImportedRefinements` and displayed by the `IntegerRange` carrier; it is the range refinement of a numeric class, not generic-bracket syntax applied to an arbitrary type (`Integer[Foo]` keeps its RBS meaning). The PHPStan-style `int<min, max>` is accepted as a deprecated input alias for one deprecation window and MUST NOT be displayed.

## Initial scalar refinements

| Rigor type | Meaning | RBS erasure |
| --- | --- | --- |
| `non-empty-string` | `String` except `""` | `String` |
| `literal-string` | String known to come from source literals and literal-only composition. v0.0.9 tracks the carrier through string interpolation `"#{...}"`, through `String#+` / `String#*` whose every operand is itself literal-bearing, and through the mutating composition methods `String#<<` / `String#concat` (whose return value is the receiver, so a literal-bearing receiver with literal-bearing args stays literal-string). | `String` |
| `numeric-string` | String that is a single, complete Ruby numeric literal — exactly the syntax that, written in Ruby source, evaluates to a `Numeric`. Spans decimal / `0x` / `0o` (or leading-zero) / `0b` / `0d` integers, underscore digit separators (`1_000`), decimal and scientific floats (`1.5`, `1E-5`), and the `r` rational / `i` imaginary suffixes (`1r`, `2i`), with at most one leading sign. A doubled sign (`--1`), multi-dot junk (`1.2.3`), whitespace padding, or a non-ASCII "digit" (full-width `１`, superscript `²`) is rejected — Ruby's lexer accepts only `[0-9]` in a numeric literal. The predicate delegates to the real Ruby parser. The base-N int-string refinements below are proper subsets. | `String` |
| `decimal-int-string` | String accepted by Rigor's Ruby decimal-integer-string predicate: an optional leading sign and one or more decimal digits, no prefix | `String` |
| `octal-int-string` | String accepted by Rigor's Ruby octal-integer-string predicate. REQUIRES the conventional prefix — `0o` / `0O` or a bare leading `0` — so it is disjoint from `decimal-int-string`; a prefix-free digit run such as `"17"` is `decimal-int-string`, not this | `String` |
| `hex-int-string` | String accepted by Rigor's Ruby hex-integer-string predicate. REQUIRES the conventional `0x` / `0X` prefix; a prefix-free hex-digit run such as `"ff"` satisfies no int-string refinement (it is `non-empty-string` at best) | `String` |
| `lowercase-string` | String equal to its lowercase normalization | `String` |
| `non-lowercase-string` | String NOT equal to its lowercase normalization (i.e. contains at least one non-lowercase character). Paired complement of `lowercase-string` under `~T` | `String` |
| `uppercase-string` | String equal to its uppercase normalization | `String` |
| `non-uppercase-string` | String NOT equal to its uppercase normalization. Paired complement of `uppercase-string` under `~T` | `String` |
| `non-numeric-string` | String NOT accepted by Rigor's Ruby numeric-string predicate. Paired complement of `numeric-string` under `~T` | `String` |
| `non-empty-lowercase-string` | `non-empty-string & lowercase-string` | `String` |
| `non-empty-uppercase-string` | `non-empty-string & uppercase-string` | `String` |
| `non-empty-literal-string` | `non-empty-string & literal-string` | `String` |
| `positive-int` | `Integer` greater than `0` | `Integer` |
| `negative-int` | `Integer` less than `0` | `Integer` |
| `non-positive-int` | `Integer` less than or equal to `0` | `Integer` |
| `non-negative-int` | `Integer` greater than or equal to `0` | `Integer` |
| `non-zero-int` | `Integer` except `0` | `Integer` |
| `Integer[1..10]` | `Integer` covered by the Ruby range literal (`positive-int` is `Integer[1..]`, `non-positive-int` is `Integer[..0]`) | `Integer` |
| `Float[0.0..1.0]` | `Float` covered by the Ruby range literal; `Float[0.0...1.0]` excludes the end, `Float[0.0..]` includes `+Infinity`, `Float[0.0...Float::INFINITY]` does not; never `NaN` | `Float` |
| `non-nan-float` | `Float[-Float::INFINITY..]`: every `Float` except `NaN` | `Float` |
| `finite-float` | `Float[-Float::MAX..Float::MAX]`: every `Float` except `NaN` and the infinities | `Float` |

The canonical lowercase string name is `lowercase-string`; `lower-string` MUST NOT be accepted as a separate alias unless a concrete usability problem appears.

## Numeric refinement scope

Integer refinements are deliberately `Integer` refinements, **not** sign refinements for all `Numeric` values. Ruby's numeric classes have different equality, ordering, and promotion behavior, so Rigor MUST NOT generalize `positive-int`, `negative-int`, or `non-zero-int` across nominal numeric boundaries.

`Integer#to_s` (and `#inspect`, which prints the identical value) with no argument, or with the literal argument `10`, is `decimal-int-string` for every `Integer` regardless of sign — the predicate's leading `-?` already spans the signed grammar, so an unbounded `Integer` receiver needs no sign proof the way a bounded `IntegerRange` receiver still does. Any other base, whether a different literal or a value that is not statically known, is `non-empty-string` only: `to_s(base)` never returns `""`, but a non-decimal base's digits carry no refinement Rigor names (`255.to_s(16)` is `"ff"`, not the `0xff` literal `hex-int-string` expects). This holds identically for a bounded, provably-non-negative `IntegerRange` receiver: base 10 still reaches `decimal-int-string` (no sign proof needed — every member is `>= 0`), but base 8 or 16 reaches `non-empty-string`, never `octal-int-string` / `hex-int-string` — `to_s(base)` does not emit the prefix those predicates require ([#1004](https://github.com/rigortype/rigor/issues/1004)).

The regex-source recogniser ([`lib/rigor/builtins/regex_refinement.rb`](../../lib/rigor/builtins/regex_refinement.rb)) narrows a matched capture the same way: a hex-digit-class body (`\h+`, `[0-9a-fA-F]+`, `[0-9a-f]+`, `[0-9A-F]+`) or an octal-digit-class body (`[0-7]+`) matches strings with no prefix (`"ff"`, `"17"`), so it maps to `non-empty-string` — the `+` / bounded `{n,}` (n >= 1) quantifier is the only property the match structurally guarantees. It MUST NOT map to `hex-int-string` / `octal-int-string`, for the identical reason. A POSIX digit-class body (`[[:digit:]]+`) maps to `non-empty-string` too, NEVER `numeric-string`: Onigmo's `[[:digit:]]` also matches Unicode decimal digits (full-width `１２３`), which `numeric-string`'s predicate rejects ([#3084](https://github.com/rigortype/rigor/issues/3084)). A pattern compiled with casefold or extended mode (`/i`, `/x`, or an inline `(?i)`/`(?x)`) falls back the same way: only those flags change what a curated shape matches — casefold widens letter classes past their refinement (`/(?<t>[a-z]+)/i` matches `"ABC"`) — while multiline and the encoding flags (`/m`, `/n`, `/e`, `/s`, `/u`) keep narrowing ([#4064](https://github.com/rigortype/rigor/issues/4064)).

Non-integer numeric refinements have separate rules:

- `Float` literal equality and exhaustiveness narrowing are refused by default. `NaN`, infinities, signed zero, and coercion-sensitive comparisons make literal partitions easy to misstate. Rigor MAY retain relational facts from float comparisons.
- A `Float` literal carrier pins the value, not its `==` class: `0.0` and `-0.0` are distinct carriers and `0.0 | -0.0` keeps both members, since `1.0 / 0.0` and `1.0 / -0.0` differ ([#1513](https://github.com/rigortype/rigor/issues/1513)). A `Complex` literal compares its parts the same way. Carrier equality stays reflexive for `NaN` even though `NaN != NaN`, so repeated `NaN` results never multiply union members. Narrowing by Ruby's own `==` / `eql?` (`x == 0.0`) still follows Ruby, where the two zeros are equal.
- `Float` ranges follow the same `cover?` definition ([ADR-109](../adr/109-ruby-native-range-notation.md) WD4): `Float[R]` is `{ x | x.is_a?(Float) && R.cover?(x) }`, displayed by the `FloatRange` carrier and erasing to `Float`. `Float[0.0...1.0]` is half-open, `Float[0.0..]` is closed at `+Infinity`, `Float[0.0...Float::INFINITY]` is finite and non-negative, and no bounded range contains `NaN`. Endpoints are Float or Integer literals (an Integer coerces, as `(0..1).cover?(0.5)` does), the spelled constants `Float::INFINITY`, `-Float::INFINITY`, `Float::MAX`, `-Float::MAX`, or absent / `nil` for the infinity on that side; `Float[nil..nil]` normalises to `Float` itself because `(nil..nil).cover?(Float::NAN)` is true, and an empty range (`Float[2.0..1.0]`, `Float[1.0...1.0]`) MUST decline as an unresolvable payload. Two spellings that cover the same doubles are the same type (`Float[0.0...1.0]` equals `Float[0.0..0.9999999999999999]`); the display keeps the written end. Two names are aliases of ranges, not a separate NaN-ness refinement: `non-nan-float` is `Float[-Float::INFINITY..]` and `finite-float` is `Float[-Float::MAX..Float::MAX]`; the display prefers the name. A `FloatRange` is accepted by `Float` and by what `Float` is-a; it accepts a covered Float literal and a contained `FloatRange`, and never accepts `Float` itself (a `Float` may be `NaN`). `Float::NAN` MUST NOT become a `Constant` carrier.
- `Float` comparison narrowing (ADR-109 WD5) narrows the truthy edge only: `x > c` and `x >= c` to the closed `Float[c..]` (one double wider than the exact `(c, ∞]`; the exact `Float[c.next_float..]` is deferred until a rule demands the removed point), `x < c` to `Float[...c]`, `x <= c` to `Float[..c]`, `x.between?(a, b)` to `Float[a..b]`, each intersected with an existing range on the tighter end. The falsy edge MUST keep the entry type, because `!(x > c)` admits `NaN`. `x.nan?` narrows only its falsy edge to `non-nan-float`; `x.finite?` only its truthy edge to `finite-float`. In a union, a `Float` member absorbs any `FloatRange` member and a `FloatRange` member absorbs one it contains, so the join after a guard names one set — and the same absorption reaches a `Float` element of a same-arity tuple or an identically-shaped hash shape ([normalization.md](normalization.md) § "Member absorption"). The normative predicate catalogue is [control-flow-analysis.md](control-flow-analysis.md).
- `Float#to_s` (and `#inspect`, same value) reaches `numeric-string` only with a finiteness proof on the receiver: `finite-float`, any `FloatRange` whose bounds are both finite doubles, or a finite `Float` literal (folded directly by constant folding, not this rule). `Float[0.0..]` is deliberately NOT such a proof — its endless upper bound is `Float::INFINITY` — while `Float[0.0...Float::INFINITY]` is, because the exclusive end drops the canonical bound to `Float::MAX`. Without a finiteness proof the result is `non-empty-string` only: `Float::INFINITY`, `-Float::INFINITY`, and `Float::NAN` all print as non-empty strings that are not Ruby numeric literals (`"Infinity"`, `"-Infinity"`, `"NaN"`).
- `Rational` is exact and ordered, but it is not an `Integer`. Future sign or range facts for `Rational` MUST be Rational-specific and MUST NOT reuse `*-int` names.
- `Complex` does not have a total ordering in Ruby, so positive, negative, and interval refinements MUST NOT apply to `Complex`. Facts about zero-ness, real parts, imaginary parts, or magnitude need explicit predicates or plugin/RBS effects.
- Mixed numeric operations and comparisons follow Ruby method dispatch and `coerce`, not subtype promotion. Refinements MUST NOT automatically cross from `Integer` to `Float`, `Rational`, or another `Numeric` class. When a mixed operation is known, the result type follows the Ruby/RBS operator signature or a trusted plugin fact; otherwise Rigor keeps a relational or dynamic-origin fact and widens conservatively.

Non-integer numeric precision is therefore opt-in through future built-ins, trusted predicates, or plugin and RBS effects, not through silent promotion of `*-int` refinements across nominal numeric boundaries.

## Initial collection and shape refinements

| Rigor type | Meaning | RBS erasure |
| --- | --- | --- |
| `non-empty-array[T]` | `Array[T]` with at least one element | `Array[T]` |
| `non-empty-hash[K, V]` | `Hash[K, V]` with at least one entry | `Hash[K, V]` |
| hash shape with optional keys | Hash with known required and optional keys | RBS record when exact, otherwise `Hash[K, V]` |
| hash shape with extra-key policy | Hash shape that is open, closed, or open only for extra keys of a known value type | RBS record when exact and closed, otherwise `Hash[K, V]` |
| read-only hash shape entry | Key whose value may be read but should not be written through the current reference | Entry mutability marker erased |
| tuple refinements | Fixed or bounded array positions | RBS tuple when exact, otherwise `Array[T]` |
| object shape | Object with known public methods or singleton capabilities | Named interface when available, otherwise `top` or nominal base |

The four empty-witness refinements — `non-empty-string`, `non-zero-int`, `non-empty-array[T]` and `non-empty-hash[K, V]` — each remove one value (`""`, `0`, `[]`, `{}`) from their base, so they accept a type only when the base accepts it AND the type proves that value absent. The proof is read off the carrier: a literal other than the removed value; an `Integer` range that does not cover `0` (`positive-int`, `Integer[-5..-1]`); a tuple of non-zero arity (`[1, 2, 3]`), since a tuple's arity is fixed; a hash shape with at least one required key, open or closed (`{ name: 1 }`), since every inhabitant holds that key; a refinement that removes the same value (`non-empty-array[1]` for `non-empty-array[Integer]`); and a predicate refinement whose predicate rejects the removed value (`decimal-int-string` for `non-empty-string`). A union is accepted when every member is, and an intersection when one member is — the base's check and the proof both on that member. Any other carrier is no proof and is rejected conservatively, even where its values happen to exclude the removed one. These overlap the removed value and MUST be rejected: the base itself (`Array[Integer]`), a range covering `0` (`non-negative-int`), the empty tuple or closed `{}`, a hash shape whose every key is optional (`{ ?name: Integer }` holds `{}`), a predicate refinement whose predicate admits the removed value (`lowercase-string` holds `""`), and a union with any such member. The same rule answers an `RBS::Extended` `return:` against the method body and a `param:` against the call's argument, so a `non-empty-array[Integer]` return accepts a body of `[1, 2, 3]` or `flag ? [1] : [2, 3]` and still reports `def.return-type-mismatch` on `flag ? [1] : []`.

Python `TypedDict` contributes the vocabulary for shape exactness: required and non-required keys, read-only entries, and open, closed, or typed-extra-key policies. Rigor adapts those ideas to Ruby hashes, options hashes, and keyword arguments. A read-only entry is a static write restriction on the current view of the value; it does **not** prove that the underlying Ruby object is frozen.

Rigor MUST NOT initially import PHPStan's `list<T>` and `non-empty-list<T>` as separate surface types. Ruby `Array[T]` already has list-like indexing semantics; `non-empty-array[T]` covers the useful refinement without adding another spelling.

## Initial type functions and operators

| Rigor form | Meaning |
| --- | --- |
| `key_of[T]` | Known keys of a record, hash shape, tuple, or shape-like type |
| `value_of[T]` | Union of known values of a record, hash shape, tuple, or shape-like type |
| `pick_of[T, K]` | Record / shape with keys restricted to those in `K` |
| `omit_of[T, K]` | Record / shape with keys in `K` removed |
| `partial_of[T]` | Record / shape with every required entry of `T` made optional |
| `required_of[T]` | Record / shape with every optional entry of `T` made required |
| `readonly_of[T]` | Record / shape with every entry of `T` marked read-only in the current view |
| `T[K]` | Indexed access into tuple, record, object shape, or generic container metadata |
| `int_mask[1, 2, 4]` | Integers representable by bitwise-or over the listed flags, including `0` |
| `int_mask_of[T]` | Bit mask derived from a finite integer literal union or constant-derived set |

`key_of[T]` is the canonical spelling. Rigor MUST NOT accept both PHPStan-style `key-of<T>` and TypeScript-style `keyof T` unless there is a concrete benefit that outweighs the extra notation.

Diagnostic display rules for these operators (and for the difference and complement operators) are defined in [type-operators.md](type-operators.md).

## Deferred or rejected imports

The following imports are intentionally not provided. Each is recorded so future proposals can refer to a single rule rather than rediscussing the rationale.

- Python `Any` and `object` MUST NOT become Rigor spellings. Rigor uses RBS `untyped` for dynamic boundaries and `top` for the greatest static value type.
- Python `Never` and `NoReturn` MUST NOT become aliases for `bot`. RBS already provides the canonical bottom type.
- Python `Protocol`, `TypedDict`, `Annotated`, `TypeGuard`, `TypeIs`, `Final`, and `ClassVar` MUST NOT become Rigor surface syntax. Their useful ideas map to RBS interfaces, Rigor shape refinements, `%a{...}` annotations, flow effects, and separate symbol or member facts.
- Python `type[C]` MUST NOT be imported as syntax. RBS already uses `singleton(C)` for class objects; a future `instance_type[T]` projection should be designed around Ruby factory APIs.
- Python numeric promotions such as `int` assignable to `float` or `complex` MUST NOT be imported directly. Ruby numeric behavior is modeled from Ruby classes and RBS signatures.
- `class-string`, `interface-string`, `trait-string`, and `enum-string` are deferred. Ruby can pass class and module objects directly, and RBS already has `singleton(C)` for class objects.
- A PHPStan `new`-like type operation remains a future candidate, but it MUST be designed around Ruby class objects rather than class-name strings. For example, a future `instance_type[T]` could project the instance type created by a class object when factory APIs need that precision.
- `non-falsy-string` and `truthy-string` MUST NOT be added because every `String` value is truthy in Ruby.
- `non-decimal-int-string` MUST NOT be a named built-in initially; use `String - decimal-int-string`.
- PHP truthiness-oriented types such as `empty`, `empty-scalar`, `non-empty-scalar`, and `non-empty-mixed` MUST NOT be imported directly. Rigor models Ruby truthiness with `false | nil` flow facts and explicit collection/string refinements.
- `Exclude`, `Extract`, and `NonNullable` MUST NOT be imported as surface aliases initially. Rigor expresses them as `T - U`, `T & U`, and `T - nil`. The opt-in `rigor-typescript-utility-types` plugin (see [ADR-13](../adr/13-typenode-resolver-plugin.md)) MAY register these TypeScript-canonical names as plugin-supplied vocabulary that resolves to the same core operators.
- TypeScript utility or mapped type aliases such as `Partial`, `Required`, `Readonly`, `Pick`, `Omit`, `Record`, `Parameters`, `ReturnType`, and `InstanceType` MUST NOT be imported as Rigor surface forms initially. The shape-projection cases (`Partial`, `Required`, `Readonly`, `Pick`, `Omit`) have canonical Rigor type functions in core (`partial_of[T]`, `required_of[T]`, `readonly_of[T]`, `pick_of[T, K]`, `omit_of[T, K]`) per the table above; `Record<K, V>` is already expressible as RBS `Hash[K, V]`. The TypeScript-canonical spellings ship through the opt-in `rigor-typescript-utility-types` plugin per [ADR-13](../adr/13-typenode-resolver-plugin.md), which translates each TS name to the matching Rigor core operator at parse time. Function-type projections (`Parameters`, `ReturnType`) and class-projection cases (`InstanceType`) remain deferred until the corresponding core operators (`params_of[F]`, `return_of[F]`, `instance_type[C]`) land.
