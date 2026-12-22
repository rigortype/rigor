# Appendix — Coming from Steep

[Steep](https://github.com/soutaro/steep) is Ruby's established RBS-driven static type checker. **Rigor reads the same `.rbs` files** — your existing signatures port over unchanged, and the two tools are complementary rather than exclusive.

## The five-second pitch

| Question | Steep | Rigor |
| --- | --- | --- |
| Source of types | `.rbs` files (mandatory at boundaries) | `.rbs` files (optional — inference fills gaps) |
| Annotations in `.rb` | `# @type` comments, `_ = x` casts | Almost none — `assert_type` / `dump_type` for introspection |
| Coverage requirement | Steepfile `check`/`signature` expects sigs | None — `rigor check lib` works with zero `.rbs` |
| Default for unannotated code | Errors when checked | Inferred precisely or `Dynamic[top]` |
| Tool focus | Strong typing on opt-in surface | Best-effort precision on every file |
| Diagnostic philosophy | Surface all type-shape mismatches | Stay silent unless the bug is provable |

## Both consume RBS: the common ground

A `.rbs` file written for Steep works in Rigor without changes: Steep checks `Slug#normalise` against its signature and errors on drift; Rigor checks the same contract under `def.return-type-mismatch` ([Chapter 8](08-understanding-errors.md)).

Because both speak RBS, the declaration-level vocabulary is identical:

| RBS form | Steep | Rigor |
| --- | --- | --- |
| `String` | `String` | `Nominal[String]` (display: `String`) |
| `Integer?` | `Integer \| nil` | `Integer \| Constant<nil>` (display: `Integer?`) |
| `Array[Integer]` / `[Integer, String]` | `Array[Integer]` / tuple | `Array[Integer]` / `Tuple[Integer, String]` |
| `{name: String, age: Integer}` | record | `HashShape{name: String, age: Integer}` |
| `_Comparable` | structural | structural facet |
| `untyped` / `bot` / `top` | `untyped` / `bot` / `top` | `Dynamic[top]` / `Bot` / `Top` |
| `bool` / `void` | `bool` / `void` | `Constant<true> \| Constant<false>` / `void` |

Rigor's internal carriers (`Constant`, `IntegerRange`, `Refined`, `Tuple`, `HashShape`) are erased to their RBS equivalents at boundaries, so a method declared `-> String` still satisfies callers even when Rigor knows it is `non-empty-lowercase-string` internally.

## Annotations in `.rb` source

Steep recognises `# @type var x: Integer`, `# @type self: Foo`, `# @type method`, and `_ = x` casts. Rigor deliberately omits in-source annotation comments in core so `.rb` files stay clean, annotations live at `.rbs` boundaries, and inference covers local assignments. When you need in-source assertions while migrating from Steep, use `T.let` / `T.cast` / `T.bind` via the `rigor-sorbet` plugin ([Chapter 10](10-sorbet.md)).

## Steepfile vs `.rigor.yml` and diagnostics

| Steep (`Steepfile`) | Rigor (`.rigor.yml`) |
| --- | --- |
| `target :lib do ... end` / `check "lib"` | `paths: [lib]` (single profile per project) |
| `signature "sig"` / `library` | `signature_paths: [sig]` (auto-detected) / `rbs_collection.lock.yaml` |
| `configure_code_diagnostics(D::Ruby.lenient/default/strict)` | `severity_profile: lenient / balanced / strict` + `severity_overrides:` |
| `# steep:ignore` / `# steep:ignore Ruby::NoMethod` | `# rigor:disable all` / `# rigor:disable call.undefined-method` / `# rigor:disable-file` |
| `Ruby::NoMethod` | `call.undefined-method` |
| `Ruby::ArgumentTypeMismatch` / `UnexpectedKeywordArgument` | `call.argument-type-mismatch` |
| `Ruby::MethodBodyTypeMismatch` | `def.return-type-mismatch` |
| `Ruby::IncompatibleAssignment` | `def.ivar-write-mismatch` (ivars; locals not flagged) |

Steep's per-target `Steepfile` lets you check `lib/` strictly and `app/` permissively; Rigor's profile is project-wide with per-rule and per-file overrides.

## "No annotations needed" — the largest practical difference

Steep expects every method on a checked path to have an RBS signature, reporting missing sigs on an unannotated `lib/`. Rigor infers what it can and stays silent on `Dynamic[top]`, producing a small set of provable body-level diagnostics with zero `.rbs` files. Steep fits greenfield type-first projects; Rigor fits existing codebases adopting types incrementally — or both can run side by side.

## What differs — and a coexistence / migration pattern

- **Steep has**: `# @type` in-source annotations, per-target `Steepfile` profiles, tighter generic instantiation in chained calls, and a longer-settled diagnostic taxonomy.
- **Rigor has**: inference without RBS, automatic refinement carriers (`non-empty-string`, `positive-int`), pure-method constant folding, plugin `dynamic_return` hooks, a concurrent Sorbet-input adapter, and cross-run per-file caching.

To run both on a Steep project sharing `sig/`:

```yaml
# .rigor.yml
paths: [lib]
severity_profile: balanced
# signature_paths is auto-detected; sig/ is shared with Steep
```

1. **Run `rigor check lib`** alongside `steep check` — Rigor surfaces narrowing-aware findings (`flow.always-truthy-condition`, `def.return-type-mismatch`) while ignoring Steep's `# @type` comments. (If Steep flags a line and Rigor does not, investigate: Steep catches sig drift that Rigor's erasure absorbs.)
2. **Optionally convert `# @type` to `T.let` / `T.cast`** (`rigor-sorbet`) if you want Rigor to honour them too.
3. **Optionally tighten `sig/` with `RBS::Extended` (`%a{rigor:v1:...}`)** — Steep treats them as ordinary comments; Rigor reads them as refinement directives.

## What's next

- [Chapter 7 — RBS and `RBS::Extended`](07-rbs-and-extended.md) — layering directives onto existing RBS.
- [Chapter 8 — Understanding errors](08-understanding-errors.md) and [manual — Diagnostics](../manual/04-diagnostics.md) — Rigor's rule catalogue and severity profiles.

Sibling appendices: [TypeProf](appendix-typeprof.md), [TypeScript](appendix-typescript.md), [PHPStan](appendix-phpstan.md), [mypy](appendix-mypy.md), [Java / C#](appendix-java-csharp.md), [Rust](appendix-rust.md), [Go](appendix-go.md), and [Elixir](appendix-elixir.md).
