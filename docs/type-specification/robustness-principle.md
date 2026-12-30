# Robustness Principle (Postel's Law for Types)

## Status

Normative.

This document defines the robustness principle that every Rigor-authored type — built-in catalog entry, inferred user-method signature, or `RBS::Extended` payload — MUST observe. Design rationale and the open questions live in [`docs/adr/5-robustness-principle.md`](../adr/5-robustness-principle.md).

## The principle

> **Returns SHOULD be as strict as can be proved without compromising soundness. Parameters SHOULD be as permissive as the body's correct behaviour permits.**

This is the type-system reading of Postel's law (the "robustness principle"): *be conservative in what you produce, be liberal in what you accept*. For Rigor specifically:

1. **Strict returns** maximise the precision of facts the inference engine can propagate downstream. A `non-negative-int` return tightens every subsequent narrowing chain that depends on the value; widening it back to `Integer` discards information for every consumer.
2. **Lenient parameters** prevent over-strict signatures from forcing callers to paste defensive coercions (`x.to_s`, `x || default`, `Array(x)`) at every call site. The narrowing tier inside the method body recovers the precise type the implementation actually needs.

Both clauses are SHOULD, not MUST: the principle directs the default choice when several correctness-preserving carriers are available. Correctness ALWAYS takes precedence over either clause.

## Where the principle applies

The principle binds wherever Rigor *authors* a type. It does NOT override RBS authorship that already exists.

| Authorship surface | Principle applies | Notes |
| --- | --- | --- |
| Built-in catalog (`data/builtins/ruby_core/*.yml`) | Yes — return tier only | Catalog overrides RBS *return* projections; parameter projections stay RBS-driven unless an `RBS::Extended` annotation is present. |
| Inferred user-method signatures | Yes — both tiers | Re-typed at the call site; the inferred return is the body's precise lattice value, the inferred parameter is the union of call-site types. |
| `RBS::Extended` annotations a user authors | Yes — both tiers | A `%a{rigor:v1:return-refinement: …}` MAY tighten the return; capability-role / `_ToFoo` parameter annotations MAY widen the parameter. |
| Hand-written RBS signatures (the user's own `.rbs` files, rbs-inline annotations) | NO | RBS authorship binds. The principle MUST NOT silently rewrite a user-supplied signature. |
| Vendored / stdlib RBS bundled with the `rbs` gem | NO | Same: those signatures bind their declared shape. The catalog tier may layer a tighter return on top, but it MUST NOT override a parameter type. |

## Strict returns: clause 1

Rigor's existing carriers are the precision tools the principle directs the analyzer to reach for. In order of decreasing precision:

| Carrier | When to prefer | Example |
| --- | --- | --- |
| `Constant[v]` | Result is statically determined | `1 + 2` → `Constant[3]` |
| `Tuple[T1, …, Tn]` | Fixed-arity heterogeneous container | `5.divmod(3)` → `Tuple[Constant[1], Constant[2]]` |
| `HashShape{k: T, …}` | Symbol-keyed record with known keys | `{name: "A", age: 30}` |
| `IntegerRange[a, b]` | Bounded integer | `Array#size` → `non-negative-int` |
| `Union[T1, …, Tn]` | Finite, small set of distinct possibilities | `n.even? ? :even : :odd` → `Constant[:even] \| Constant[:odd]` |
| `Nominal[Class[args]]` | A class with applied generic arguments | `Array#map { String }` → `Array[String]` |
| `Nominal[Class]` | Raw nominal | `Object#dup` → `self` (still a nominal) |
| `Dynamic[T]` | Last-resort gradual fallback | When nothing more specific can be proved |

A clause-1 candidate MUST NOT be adopted if it would falsely exclude values that the implementation actually returns. The principle is "as strict as proven", not "as strict as imaginable".

### Concrete patterns

- **Bounded integers from container queries.** `Array#size`, `String#length`, `Hash#size`, `Set#size`, `Range#size` SHOULD return `non-negative-int` rather than `Nominal[Integer]`. The bound is a structural truth (no negative size) and propagates through every subsequent comparison. `Range#size` answers `nil` for a range it does not count, so unless the element type is `Integer`, `Float`, `Rational`, `Complex` or `Numeric` itself (`nil` aside; a subclass of `Numeric` may not be counted) a condition on the size MUST NOT be reported as always true or false on the strength of that bound. The type keeps the bound.
- **Iterator-block parameters.** `Integer#times`, `Integer#upto`, `Integer#downto`, `Range#each`, and similar SHOULD bind the block's index parameter to the precise `IntegerRange` of the iteration domain rather than to the container's element type alone. `Integer#step` (positional or `by:` / `to:`) MUST bind `Integer` only when the limit and the step are Integer too (absent, or a `nil` limit, counts): a Float step or a finite Float limit makes the block yield Floats and a Rational step yields Rationals, so a call with any non-Integer operand keeps the RBS `Numeric` binding. An untyped operand may be either, so the parameter binds `Dynamic[Numeric]`, which reports no missing method ([#1783](https://github.com/rigortype/rigor/issues/1783)). The block-less form MUST apply the same rule to the elements of the `Enumerator::ArithmeticSequence` it returns, carried as `Enumerator::ArithmeticSequence[Integer]` (or `[Dynamic[Numeric]]`) and read by the sequence's `each` block and every method it inherits from `Enumerator` / `Enumerable` (`map`, `select`, `to_a`, `first`, `lazy`, …). Past an infinite Float limit the two forms part: `1.step(Float::INFINITY, 2) { … }` yields Integers but its sequence yields Floats, and a Float limit is a non-Integer operand either way, so the sequence keeps the RBS `Numeric` elements ([#1794](https://github.com/rigortype/rigor/issues/1794)).
- **Bounded floats from folds** ([ADR-109](../adr/109-ruby-native-range-notation.md)). A draw, a monotone function, and a clamp all land in an interval the call names, and that interval is a `FloatRange` / `IntegerRange`: `rand(a..b)` and `Random.rand(a..b)` SHOULD return the literal range itself (the bare and `rand(n)` forms are left to RBS, since the corpus reads them as its unknown-value oracle); `Math.sqrt` / `exp` / `log` and the other monotone functions over a bounded argument SHOULD return the range between the images of its bounds, and MUST decline when a bound lies below the function's domain (the value that reaches it raises); `abs`, `clamp(lo, hi)` and `clamp(range)` on a bounded receiver SHOULD narrow to the bracket, and on a plain `Integer` / `Float` receiver SHOULD return the bracket entire — `clamp` lands inside the bracket whatever bounds the receiver carries, so `i.clamp(1, 9)` and `i.clamp(1..9)` are both `Integer[1..9]`. The bracket's endpoints MUST be literals of the receiver's own class: a mixed bracket (`1.clamp(0.5, 2.5)`) returns the receiver OR a bound, whose class is a union, and MUST decline. An exclusive end (`clamp(1...9)`) and a reversed bracket both raise at run time and MUST decline on every receiver. A bounded Float never holds `NaN`, so `nan?` on it is `false` and `finite?` is decided by its bounds; `floor` / `ceil` / `round` / `to_i` map finite bounds onto an `IntegerRange` and MUST decline on an infinite bound, which raises `FloatDomainError` for the value that reaches it. A plain `Float` receiver takes none of the others: it may be `NaN`. `clamp` is the exception, and soundly so — a `NaN` receiver raises inside the comparison, so a call that returns is inside the bracket, which no `FloatRange` holds `NaN` in either.
- **Tuple-shaped returns.** Methods that return a fixed-arity heterogeneous array (e.g. `Integer#divmod`) SHOULD surface as `Tuple[…]` so multi-target destructuring threads the per-slot type into locals.
- **Constant folding under the catalog.** Any method classified `:leaf` / `:trivial` / `:leaf_when_numeric` whose receiver and arguments are concrete constants SHOULD fold to a `Constant`. The `MethodCatalog` layer is the toolchain that observes clause 1 across the broadest method surface.

### Platform-host portability

The strict-as-proven envelope EXCLUDES Constants whose value depends on the analyzer host's platform when the user's deployment target may differ. `File.basename`, `File.dirname`, `File.extname`, `File.join`, `File.split`, and `File.absolute_path?` all read `File::SEPARATOR` / `File::ALT_SEPARATOR` and produce different answers on Windows vs POSIX hosts. The default Rigor mode declines to fold them so the inferred type stays portable.

Configuration opt-in (`fold_platform_specific_paths: true` in `.rigor.yml`) trades platform-portability for the precision payoff. Single-platform projects (most internal tooling, server-only deployments) MAY enable it; the default is off so an analyzer running on a developer's macOS machine never silently bakes POSIX-specific path semantics into a project that also runs on Windows CI.

The reserved `non-empty-string` refinement (see [imported-built-in-types.md](imported-built-in-types.md)) is the planned platform-agnostic tightening for the path-method returns. It surfaces "result is a non-empty String" without committing to a specific separator. Until the refinement infrastructure ships, the path methods land at `Nominal[String]` in default mode.

### When clause 1 yields

- **The contract is for all callers**, not the current call site. A signature describes the method's promise to every caller; clause 1 does NOT permit tightening a method's signature for a specific call. That work belongs to `ConstantFolding` and the per-call-site dispatcher tier.
- **The body genuinely returns the wider type.** `Array#each` returns `self`, not the block's return type. `Object#tap` returns `self`. Clause 1 does NOT permit advertising a tighter return that the body never produces.
- **The user has supplied an RBS signature.** A hand-written or rbs-inline-supplied return type binds; clause 1 only operates when Rigor authors the signature.

## Lenient parameters: clause 2

Parameter authorship reaches for the widest correctness-preserving carrier. In order of decreasing leniency:

| Carrier | When to prefer | Example |
| --- | --- | --- |
| Capability role (`_ReadableStream`, `_ToS`, …) | The body uses only the methods the role lists | `def write(stream) = stream.write(...)` → `_Writable` |
| Structural interface (RBS `interface _Foo`) | The body uses a small fixed surface | `def each(enum)` → `_Each[T]` |
| `Union[T1, T2]` | The body handles each case explicitly | `def render(content) = content.nil? ? "" : content.to_s` → `String \| nil` |
| `Nominal[Superclass]` | The body uses only superclass methods | `def add(numeric)` → `Numeric`, not `Integer` |
| `Nominal[ExactClass]` | The body genuinely requires this class | `def freeze_string(s)` → `String` only |

A clause-2 candidate MUST NOT be adopted if it would let a value reach the body that the body cannot correctly handle. The principle is "as permissive as the body permits", not "as permissive as imaginable".

### Concrete patterns

- **Capability roles over nominal classes.** When a method uses only `:write` on its argument, the parameter type SHOULD be `_Writable` (a structural role) rather than `IO`. This frees `StringIO`, `Tempfile`, custom mock objects, and any future class to satisfy the contract.
- **Structural interfaces via `RBS::Extended`.** When a method's argument needs to expose a small set of methods, an `interface _Foo` declaration in RBS plus a `%a{rigor:v1:conforms-to _Foo}` annotation on the parameter is preferred over enumerating concrete classes in a union.
- **Nilable parameter when the body checks.** When the body has a `return if x.nil?` guard or equivalent narrowing, the parameter SHOULD be `T | nil` rather than `T`. The narrowing tier recovers the precise non-nil type inside the body.
- **Numeric supertypes.** A method that uses only `+`, `-`, `*`, `<=>` on its arguments SHOULD parameter-type as `Numeric` rather than `Integer`, even if the test suite happens to pass only integers.

### The workaround-multiplication anti-pattern

If a method's parameter is over-strict, callers paste workarounds at every call site:

```ruby
# Over-strict: render expects String only
render(content || "")
render(other.to_s)
render(nullable_field.to_s)
```

The workarounds become load-bearing — replacing them later is hard because they hide their intent. Clause 2 prevents this by *erring toward leniency at design time*. The cost of a slightly wider parameter type at the method boundary is far smaller than the cost of compounding workarounds across the codebase.

### When clause 2 yields

- **The body cannot handle the wider type.** A method that calls `arg.bit_length` cannot accept `Numeric` because `Float#bit_length` does not exist. The parameter MUST stay `Integer`.
- **The wider type would mask programmer errors.** Accepting `Object` because the body uses only `to_s` would let `nil.to_s` reach the body silently; if the contract is "non-nil string-ish", `_ToS` (a role that excludes nil) is the right widening, not `Object`.
- **The parameter is on a public boundary the user has documented as nominal.** When the user's RBS signature binds the parameter to a specific class, the principle does not override.

## Interaction with other rules

- **RBS round-trip ([ADR-1](../adr/1-types.md))**: RBS → Rigor remains lossless. Rigor → RBS remains conservatively erasing. The principle directs Rigor's authorship choices but does not change the boundary contract.
- **Subtyping vs. gradual consistency ([relations-and-certainty.md](relations-and-certainty.md))**: clause 2 widening is a subtyping move (a more permissive parameter is a supertype of a stricter one); it does NOT collapse `Dynamic[T]` into `top`.
- **Trinary certainty ([relations-and-certainty.md](relations-and-certainty.md))**: a clause-1 strict return type can still produce `maybe` answers when the precision is exactly at the boundary. The principle does not force `yes`/`no` answers where `maybe` is correct.
- **Narrowing ([control-flow-analysis.md](control-flow-analysis.md))**: clause 2 widening pairs deliberately with the narrowing tier. A wider parameter feeds a narrowing-recovered precise body — these two are designed together, not separately.
- **Erasure ([rbs-erasure.md](rbs-erasure.md))**: a strict return MAY erase to a wider RBS form on export. Clause 1 produces a strict carrier *internally*; erasure presents whatever the export rule requires. The user's view through `rigor type-of` shows the strict form.
- **Inference budgets ([inference-budgets.md](inference-budgets.md))**: clause 1 is bounded by the same budgets as the rest of the engine. A strict return that would require unbounded computation MUST yield to the budget; the principle does not authorise unbounded inference.
- **Override signature checking ([ADR-35](../adr/35-override-signature-compatibility.md), shipped v0.1.15)**: where this principle *biases inferred* signatures toward substitutability, the `def.override-*` rule family *verifies authored* ones across a project-defined hierarchy — `def.override-return-widened` is the return-covariance counterpart of clause 1, and `def.override-param-narrowed` the parameter-contravariance counterpart of clause 2. The rules fire only when both the override and the shadowed ancestor carry an author-supplied signature (inference-only either side stays silent, so the principle's authorship choices are never themselves flagged), and severity maps through `severity_profile:`. Constructors and copy hooks (`initialize`, `initialize_copy`, `initialize_dup`, `initialize_clone`) are outside substitutability — `Class#new`, `dup` and `clone` reach them on the receiver's own class and discard their return — so none of the three rules applies to them ([ADR-35 WD10](../adr/35-override-signature-compatibility.md#wd10--object-lifecycle-hooks-are-outside-the-substitutability-frame)).

## Specification-level summary

| Position | Direction | Choose carrier with |
| --- | --- | --- |
| Return | Tighter (clause 1) | Smallest correctness-preserving value set |
| Parameter | Wider (clause 2) | Largest correctness-preserving value set |

When the choice is ambiguous, the analyzer SHOULD log the candidates so the catalog author or rule author can curate. When the choice would compromise correctness, the analyzer MUST yield to the safe (less precise / less permissive) option.
