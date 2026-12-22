# The Rigor Handbook

A walkthrough of Rigor's type model written for Ruby programmers — no prior static-typing background assumed. Read top to bottom for the first pass; come back to individual chapters for reference once you know what you are looking for.

## Who this is for

You write Ruby for a living, you have run into a `NoMethodError` on `nil` more than once, and you want to know:

- What does `rigor check` actually look at?
- Why did it flag this expression — or, more often, why didn't it flag the one I expected it to?
- When inference falls short, how do I push it further without writing annotations all over my `.rb` files?

The handbook answers those questions. The [normative type specification](../type-specification/README.md) is the binding source for edge cases, and the [User Manual](../manual/README.md) covers installation, CLI flags, configuration keys, baselines, and CI.

## Table of contents

1. [**Getting started**](01-getting-started.md) — running `rigor check`, reading diagnostics, and the "no annotations needed" stance.
2. [**Everyday types**](02-everyday-types.md) — constants, integer ranges, refinements, unions, and `Dynamic[top]`.
3. [**Narrowing**](03-narrowing.md) — how `if`, `case`, and predicate methods sharpen a variable's type along each branch.
4. [**Tuples and hash shapes**](04-tuples-and-shapes.md) — structural carriers for `[a, b, c]` and `{key: value}` literals, plus shape projections (`pick_of`, `omit_of`, `partial_of`, `required_of`, `readonly_of`).
5. [**Methods and blocks**](05-methods-and-blocks.md) — argument typing, return-type inference, block parameters, and arity.
6. [**Classes**](06-classes.md) — instance-side vs class-side, `self`, `attr_accessor`, and `Data.define`.
7. [**RBS and RBS::Extended**](07-rbs-and-extended.md) — nudging inference with `.rbs` files, inline-RBS comments, and `%a{rigor:v1:…}` directives.
8. [**Understanding errors**](08-understanding-errors.md) — reading diagnostics, why a rule fires or stays silent, and how to quiet it (catalogue in [manual — Diagnostics](../manual/04-diagnostics.md)).
9. [**Plugins**](09-plugins.md) — when to reach for a plugin, with pointers to [examples/](../../examples/README.md) and [plugins/](../../plugins/README.md).
10. [**Coexisting with Sorbet**](10-sorbet.md) — using [`rigor-sorbet`](../../plugins/rigor-sorbet) to read `sig { ... }`, RBI files, and `T.let` / `T.cast` / `T.must` / `T.unsafe` without rewriting in RBS.
11. [**Generating RBS with rigor sig-gen**](11-sig-gen.md) — emitting RBS from inference results, `--print` / `--diff` / `--write` / `--check` modes, `--params` policies, and RSpec-aware observations.
12. [**Lightweight HKT (JSON.parse and friends)**](12-lightweight-hkt.md) — how Rigor models recursive sum types like `JSON.parse` / `YAML.safe_load`, call-site discriminators, and custom `.rbs` overlays.

### Appendix — Coming from another type checker

A cross-language reference mapping Rigor's vocabulary onto the mental models of other tools:

- [**Coming from TypeScript**](appendix-typescript.md) — structural vs nominal-with-refinements, `unknown` / `any` / `never` ↔ `Top` / `Dynamic[top]` / `Bot`, and type guards ↔ `predicate-if-true`.
- [**Coming from PHPStan**](appendix-phpstan.md) — shared refinement vocabulary (`non-empty-string`, `Integer[min..max]`, `numeric-string`), `@phpstan-assert*` ↔ `RBS::Extended`, and baselines.
- [**Coming from mypy / Pyright**](appendix-mypy.md) — gradual typing parallels, `Literal` ↔ `Constant`, `TypeGuard` / `TypeIs` ↔ predicates, and `Protocol` ↔ RBS `interface`.
- [**Coming from Steep**](appendix-steep.md) — sharing `.rbs` files between Steep and Rigor, what each tool adds, and running both together.
- [**Coming from TypeProf**](appendix-typeprof.md) — whole-program vs local inference, `rigor sig-gen` vs `typeprof`, and diagnostics vs RBS output.
- [**Coming from Java or C#**](appendix-java-csharp.md) — inference-first vs annotate-first, records ↔ `Data.define`, `Optional<T>` / `string?` ↔ `T?`, variance, and unreachable-clause checks.
- [**Coming from Rust**](appendix-rust.md) — `Option<T>` ↔ `T?`, `Result` ↔ raising, `enum` ↔ `Data.define` unions, `match` ↔ `case`/`in`, and traits ↔ RBS structural interfaces.
- [**Coming from Go**](appendix-go.md) — implicitly satisfied `interface` ↔ RBS `interface`, `any` ↔ `Dynamic[top]`, type switch ↔ `case`/`in`, and unions / refinements.
- [**Coming from Elixir**](appendix-elixir.md) — gradual typing and success-typing parallels, pattern matching + guards ↔ narrowing, and set-theoretic types (`~T`, `T - U`).

### Appendix — Protocols and structural typing

- [**Protocols, interfaces, and structural typing**](appendix-protocols-and-structural-typing.md) — untangles RBS structural `interface` (like Go's `interface` or Python's `Protocol`) from plugin-declared, path-scoped protocol contracts, with a "which one do I want?" guide.

### Appendix — Connections to type theory

- [**Connections to type theory**](appendix-type-theory.md) — maps Rigor's vocabulary onto formal type-theory concepts (lattice, subtyping vs gradual consistency, variance, occurrence typing, effect systems) and lists non-goals.
- [**The Liskov Substitution Principle**](appendix-liskov.md) — why LSP applies to Ruby, how Rigor's "strict returns, lenient parameters" rule aligns with covariant returns and contravariant parameters, and which behavioural obligations Rigor does not enforce.

## How to read this handbook

Each chapter is short on theory and long on examples. Every example is real Ruby that runs under MRI as written; the prose around it is what `rigor check` would say about that code.

When you see an `assert_type(...)` line in a snippet, that is Rigor's introspection helper, not a runtime check — it pins the inferred type at that program point so you can compare the prose to the actual analyzer output. `dump_type(...)` is the same idea but emits a notice instead of failing on mismatch.

Snippet conventions:

```ruby
n = 1 + 2
assert_type("3", n)  # Rigor folds the literal sum
```

means: at the `assert_type` call, Rigor's inference for `n` is `3` — the folded literal value.

Wording convention — **"interface"**: Rigor's RBS `interface` is *structural* (like Go's `interface` or Python's `Protocol`), not nominal (like Java's `implements`). Chapters qualify it on first use as **"structural interface"** or **"RBS interface."**

Deeper reference documents outside the handbook:

- [`docs/types.md`](../types.md) — one-page mental model.
- [`docs/type-specification/`](../type-specification/README.md) — normative type specification.

## Non-goals

The handbook is meant to be readable cover-to-cover in a few hours. To keep it short:

- It does **not** introduce Ruby itself (`def`, `class`, blocks, modules, `attr_*`, regex, RBS basics are assumed).
- It does **not** cover every edge case (those live in the [type specification](../type-specification/README.md)).
- It does **not** cover plugin authoring — that is the job of [examples/](../../examples/README.md). Chapter 9 is a one-page pointer.
