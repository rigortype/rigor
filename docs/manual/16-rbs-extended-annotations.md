# RBS::Extended annotations

Plain RBS can say a method returns `String`, not that it returns a *non-empty*
string, narrows an argument on `true`, or satisfies a structural interface.
Rigor reads that extra information from **`RBS::Extended` annotations** —
ordinary RBS `%a{...}` annotations under a reserved `rigor:v1:` key — without
breaking other RBS tools, which preserve or ignore them.

In `*.rbs` files, place them on the method or class declaration:

```rbs
%a{rigor:v1:return: non-empty-string}
def read_name: () -> String
```

You may also write them **in a `.rb` file** as inline-RBS comments. Rigor reads
three spellings (the first only under `reader: rbs-inline`):

```rb
class Reader
  # Own line (`reader: rbs-inline` only):
  # @rbs %a{rigor:v1:return: non-empty-string}
  # @rbs return: String
  def read_name = "x"

  # Same line, `@rbs` method type:
  # @rbs %a{rigor:v1:return: non-empty-string} () -> String
  def title = "x"

  # Same line, `#:` method type:
  #: %a{rigor:v1:return: non-empty-string} () -> String
  def label = "x"
end
```

Multiple annotations may precede the method type
(`#: %a{pure} %a{rigor:v1:return: non-empty-string} () -> String`). Use the
same-line spelling: Rigor's default built-in reader reads same-line annotations
and drops own-line ones with a
[`plugin.rbs-inline.source-rbs-annotation-not-honoured`](plugins/rigor-rbs-inline.md#configuration)
notice, whereas the `rbs-inline` gem's `--output` drops same-line method types
([ADR-111](../adr/111-inline-refinement-carrier.md)). Unparseable method types
after a same-line annotation leave the method untyped and report
[`plugin.rbs-inline.source-rbs-annotation-not-honoured`](plugins/rigor-rbs-inline.md#annotation-failure-shapes).

Rigor ingests inline annotations by default (using `rbs` 4.1+'s built-in parser,
or the `rbs-inline` gem on older `rbs`;
[ADR-93](../adr/93-default-rbs-inline-ingestion.md),
[ADR-141](../adr/141-builtin-inline-rbs-reader-default.md)). `# rigor:` comments
remain suppression-only.

### The `@extrbs` comment: what RBS cannot spell, stated once

To avoid stating a type twice (plain RBS plus `%a{}`), use a `# @extrbs`
comment ([ADR-112](../adr/112-extrbs-comment-channel.md)):

```rb
class Reader
  # @extrbs return: non-empty-string
  def read_name = "x"

  # @extrbs limit: Integer[1..100]
  # @rbs return: Array[String]
  def first(limit) = []

  # @extrbs (non-empty-string id, ?Integer[1..10]) -> positive-int
  def lookup(id, depth = 1) = 1

  # @extrbs %a{pure}
  def size = 0
end
```

`@extrbs` accepts `name: T`, `return: T`, `(T) -> U`, and `%a{…}` using the
refinement vocabulary (`non-empty-string`, `Integer[1..10]`, `positive-int`, …).
`# @extrbs return: T` maps to `%a{rigor:v1:return: T}`, and `# @extrbs name: T`
maps to `%a{rigor:v1:param: name is T}`. Method types match `def` parameters
positionally and keywords by name.

- **No magic comment.** Rigor reads `@extrbs` without `# rbs_inline: enabled`;
  other tools treat it as a normal comment.
- **Standalone or beside `@rbs` / `#:`.** Alone, Rigor derives the plain RBS type
  (`String` for `non-empty-string`). Beside `@rbs` / `#:`, that line binds and
  `@extrbs` refines it (disjoint refinements report `rbs.contradicting-signature`).
  A plain-RBS `@extrbs` beside an `@rbs` / `#:` for the same slot is ignored and
  reported.
- **Placement.** Put `# @extrbs` first in the comment block with one space after
  `#` (extra leading spaces under `# @rbs` are treated as continuation lines).
- **Plain RBS belongs in `@rbs` / `#:`.** Steep and Sorbet only read those, not
  `@extrbs`.
- **Scope and errors.** Class names resolve where the method is declared
  (unresolved names report `dynamic.rbs-extended.unresolved`). Unreadable lines
  (misplaced, unknown parameter, splat/block/overload in method type, duplicate
  slot, or not above a `def`) are ignored and report
  [`plugin.rbs-inline.source-rbs-annotation-not-honoured`](plugins/rigor-rbs-inline.md#extrbs-lines)
  at `:info`.

For normative rules (conflicts, merging, provenance) see
[`docs/type-specification/rbs-extended.md`](../type-specification/rbs-extended.md);
for a walkthrough see [handbook chapter 7](../handbook/07-rbs-and-extended.md).

## Per-method directives

Each `%a{rigor:v1:<directive> …}` annotation sits immediately above `def`.
Multiple directives compose independently of order.

| Directive | Effect |
| --- | --- |
| `rigor:v1:return: T` | Override the RBS-declared return type with `T` at every call site. |
| `rigor:v1:param: name [is] T` | Tighten parameter `name` to `T` at call sites and inside the method body (`is` is optional). |
| `rigor:v1:predicate-if-true target is T` | Refine `target` to `T` on the **true** branch when used as a condition. |
| `rigor:v1:predicate-if-false target is T` | Refine `target` to `T` on the **false** branch. |
| `rigor:v1:assert target is T` | Refine `target` after the method returns normally. |
| `rigor:v1:assert-if-true target is T` | Refine `target` when the method returns a truthy value. |
| `rigor:v1:assert-if-false target is T` | Refine `target` when the method returns `false` or `nil`. |

`target` is a named RBS parameter (`(untyped value)`, not `(untyped)`) or `self`.

### Predicates — narrowing through a guard

Predicates model TypeScript type guards or Python `TypeGuard` / `TypeIs`:

```rbs
%a{rigor:v1:predicate-if-true value is String}
%a{rigor:v1:predicate-if-false value is ~String}
def string?: (untyped value) -> bool

%a{rigor:v1:predicate-if-true self is LoggedInUser}
def logged_in?: () -> bool
```

After `if string?(x)`, `x` is `String` in `then` and has `String` removed in `else`.

### Assertions — narrowing after a call

Use `assert` for methods that raise unless a fact holds, and `assert-if-true` /
`assert-if-false` when the return boolean carries the fact:

```rbs
%a{rigor:v1:assert value is String}
def assert_string!: (untyped value) -> void

%a{rigor:v1:assert-if-true value is String}
def valid_string?: (untyped value) -> bool
```

After `assert_string!(x)` returns, `x` is `String` for the rest of the scope.

## The payload type grammar

The right-hand side of `return:`, `param:`, `assert*`, and `predicate-if-*`
accepts:

- an **RBS class name** (`String`, `::Foo::Bar`); or
- a **refinement payload** from
  [`imported-built-in-types.md`](../type-specification/imported-built-in-types.md),
  such as `non-empty-string` or `positive-int`.

Supported parameterised and bounded forms include `non-empty-array[Integer]`,
`non-empty-hash[Symbol, Integer]`, `Integer[1..10]`, `Float[0.0...1.0]`
(Ruby range literals; `int<1, 10>` is deprecated and reports
`dynamic.rbs-extended.deprecated-form`), `non-nan-float`, and `finite-float`.
Type arguments also accept Symbol/String literal tokens and unions
(`pick_of[T, :name | :email]`, `Pick[T, "name" | "email"]`).

Negation (`~T`) is allowed on **class-name** payloads (typical in false
predicates), not on refinement payloads. For explicit difference types, prefer
`T - U` ([type-operators.md](../type-specification/type-operators.md)).

## `conforms-to` — a checked structural contract

`conforms-to` makes structural compatibility an explicit, always-checked
contract on a class even when no call site exercises it:

```rbs
%a{rigor:v1:conforms-to _RewindableStream}
class MyBuffer
end
```

Missing methods fire
[`rbs_extended.unsatisfied-conformance`](04-diagnostics.md#rule-rbs_extended-unsatisfied-conformance).
Multiple `conforms-to` directives combine as an intersection.

## Effect envelopes — bounding what a method *does*

`%a{pure}` (no effects) and `%a{rigor:v1:effect <labels>}` (comma-separated
[effect labels](19-effect-labels.md)) attach to a method or `class` / `module`
(distributing to its own methods, nearest wins). Both tolerate mutating
method-local allocations:

```rbs
class UserRepository
  %a{rigor:v1:effect io.db, nondeterministic.time}
  def find: (Integer) -> User

  %a{pure}
  def slug: (String) -> String
end
```

They also work as same-line inline-RBS comments in `.rb` files (preferred when
you only want the bound without redeclaring the whole signature in `.rbs`):

```rb
class UserRepository
  #: %a{rigor:v1:effect io.db} (Integer id) -> User
  def find(id) = User.find(id)

  #: %a{pure} (String s) -> String
  def slug(s) = s.strip.downcase
end
```

Class/module-line `# @rbs %a{pure}` requires `reader: rbs-inline`.

When effect collection is enabled (default since v0.5.0; disable with
`effects: false` in `.rigor.yml`):

- Proven effects escaping the bound fire
  [`effect.envelope-exceeded`](04-diagnostics.md#rule-effect-envelope-exceeded)
  at `def`.
- An unrecognised label makes the **whole annotation** unbounded (never
  manufacturing false findings) and fires
  [`effect.unknown-label`](04-diagnostics.md#rule-effect-unknown-label) at the
  declaration.

Envelopes check only the **proven** lane; declared (`≤`) labels pass `%a{pure}`
silently. See [Effect labels](19-effect-labels.md).

## Higher-kinded type directives

Declaration-level directives register and define defunctionalised type
constructors for lightweight HKT ([ADR-20](../adr/20-lightweight-hkt.md)),
taking **space-separated `key=value` pairs** on a `class` / `module`:

| Directive | Effect |
| --- | --- |
| `rigor:v1:hkt_register: uri=<uri> arity=<int> variance=<v1>,… bound=<class\|untyped>` | Register a type-constructor URI, arity, variance, and erasure bound. |
| `rigor:v1:hkt_define: uri=<uri> params=<P1>,… body=<body-text>` | Bind the URI to a union-tree type-function body (`body=` consumes the rest). |

```rbs
%a{rigor:v1:hkt_register: uri=json::value arity=1 variance=out bound=untyped}
%a{rigor:v1:hkt_define: uri=json::value params=K
   body=nil | true | false | Integer | Float | String |
        Array[App[json::value, K]] | Hash[K, App[json::value, K]]}
module JsonOverlay
end
```

See [handbook chapter 12](../handbook/12-lightweight-hkt.md) for a walkthrough.

## Authoring rules

- The plain RBS signature is the compatibility contract; annotations only refine it.
- Always use the versioned `rigor:v1:` prefix (unversioned `rigor:` is invalid).
- Multiple annotations on one node are order-independent; duplicates are idempotent.
- Conflicting directives report diagnostics; Rigor never silently picks a winner.
- Unrelated annotation keys are preserved; plain RBS export
  ([RBS erasure](../type-specification/rbs-erasure.md)) drops Rigor-only
  annotations unless asked to keep them.

## See also

- [`docs/type-specification/rbs-extended.md`](../type-specification/rbs-extended.md)
- [`imported-built-in-types.md`](../type-specification/imported-built-in-types.md)
- [handbook chapter 7](../handbook/07-rbs-and-extended.md)
- [Inspecting inferred types](05-inspecting-types.md) (`assert_type` / `dump_type`)
