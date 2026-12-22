# Appendix — Coming from TypeProf

[TypeProf](https://github.com/ruby/typeprof) is Ruby's official type *inference* tool — a type-level abstract interpreter maintained inside Ruby core that reads un-annotated `.rb` files and deduces types. **Rigor and TypeProf share TypeProf's headline promise**: neither asks you to write `.rbs` first. Where the Steep appendix opens with "both consume the same RBS," this one opens with the inverse: both *produce* type information from plain Ruby. The differences are in *how* they infer and *what they do with the result*.

## The five-second pitch

| Question | TypeProf | Rigor |
| --- | --- | --- |
| Primary job | Generate RBS prototypes from Ruby | Check Ruby for provable bugs (`rigor check`) |
| Needs `.rbs` to start? | No — infers from `.rb` | No — infers from `.rb` |
| Inference strategy | Whole-program abstract interpretation from entry points | Local, per-method inference with budgets + catalog |
| Scale target | Small files / prototyping pass | Whole codebase, incrementally, cached |
| Default output | RBS signatures (+ some errors as a side effect) | Diagnostics (+ RBS on demand via `sig-gen`) |
| Diagnostic philosophy | Report what abstract interpretation stumbles on | Stay silent unless the bug is provable |
| Literal precision | Widens to nominal in output (`1` → `Integer`) | Keeps `Constant<1>`, refinements, `IntegerRange` |

`rigor sig-gen` ([Chapter 11](11-sig-gen.md)) is the feature that overlaps most directly with TypeProf's CLI.

## Both infer without annotations — the common ground

TypeProf and Rigor both give you useful output on a `lib/` directory with zero `.rbs` files:

```ruby
# slug.rb — no sig/ directory anywhere
class Slug
  def normalise(raw)
    raw.strip.downcase
  end
end
```

Given a call site passing a `String`, TypeProf emits `def normalise: (String) -> String`. Rigor infers the body locally against its core/stdlib catalog — no entry point or harness required — and `sig-gen` emits the same signature while internally tracking finer carriers that erase to `String` at the boundary.

## Type vocabulary — TypeProf output vs Rigor carriers

TypeProf emits RBS, and Rigor reads and erases to the same RBS. Inside the analyzer, Rigor carries richer precision and erases it only at the boundary:

| Ruby expression | TypeProf output | Rigor internal (display) |
| --- | --- | --- |
| `1` | `Integer` | `Constant<1>` (erases: `Integer`) |
| `"foo".upcase` | `String` | `Constant<"FOO">` (erases: `String`) |
| `[1, "a"]` | `[Integer, String]` | `Tuple[Constant<1>, Constant<"a">]` |
| `{name: "x", age: 1}` | `{name: String, age: Integer}` | `HashShape{name: …, age: …}` |
| `x` unknown | `untyped` | `Dynamic[top]` (display: `untyped`) |
| `nil`-or-`Integer` | `Integer?` | `Integer \| Constant<nil>` (display: `Integer?`) |
| a `> 0`-guarded int | `Integer` | `positive-int` refinement (erases: `Integer`) |

Both tools do flow-sensitive narrowing on type-identity predicates (`is_a?` / `nil?`), but TypeProf lacks Rigor's value-predicate refinement layer (`unless s.empty?` → `non-empty-string`) and pure-method constant folding.

## Analysis model — the largest conceptual difference

**TypeProf is a whole-program abstract interpreter.** It walks from entry points and *executes at the type level*, propagating argument types into callee bodies and return types back out. It can infer a method's parameter types purely from how it is called — at the cost of combinatorial blow-up on large, polymorphic codebases. TypeProf is positioned for small programs, single files, or a starting-point RBS pass.

**Rigor is a local, budgeted inferrer with a catalog at the boundary.** It infers one method at a time, looking up callees in a catalog (core, stdlib, gem RBS, plugins) rather than re-interpreting callee bodies. Unresolved calls become `Dynamic[top]` and stop there. Rigor will not deduce a parameter type from a single call site the way TypeProf can, but explicit inference budgets and per-file caching keep it fast across whole codebases.

| | TypeProf | Rigor |
| --- | --- | --- |
| Unit of analysis | Whole program from entry points | One method at a time |
| Cross-method types | Re-interprets callee body | Looks up callee in catalog |
| Infers params from call sites? | Yes (its signature move) | No (params default to `Dynamic[top]`) |
| Bounded? | By practical blow-up limits | By explicit inference budgets |
| Incremental / cached? | TypeProf 2 / `--lsp` improves this | Per-file cache across runs |

## RBS generation — `typeprof` CLI vs `rigor sig-gen`

| | `typeprof foo.rb` | `rigor sig-gen` |
| --- | --- | --- |
| Output | RBS to stdout | RBS via `--print` / `--diff` / `--write` |
| Param types | Inferred from call sites | Conservative (`untyped` by default; `--params=observed` opt-in) |
| Existing sigs | Regenerates from scratch | `new-file` / `new-method` / `tighter-return`; never clobbers tighter human returns |
| Driving signal | One-shot prototype to hand-edit | Gaps in `sig-gen` feed back into better inference |

## Tests as inference fuel — the bidirectional question

- **Tests → method types**: TypeProf has no concept of "a test" — it executes specs as ordinary Ruby call sites, so `Foo.new.bar(42)` in a spec teaches TypeProf that `bar` takes `Integer`. Rigor's `rigor check` never reads `spec/` to tighten parameters. Tests feed parameters only in the opt-in `rigor sig-gen --params=observed --observe=spec/` path ([Chapter 11](11-sig-gen.md)), which structurally recognises `subject`, `let`, and `described_class`:

```ruby
RSpec.describe Calc do
  subject { Calc.new }                  # :subject → Nominal[Calc]
  let(:other) { Calc.new }              # :other   → Nominal[Calc]
  it { subject.greet("Alice") }         # observed: Calc#greet receives String
  it { described_class.new.add(1, 2) }  # observed: Calc#add receives Integer, Integer
end
```

  Under the robustness principle (strict returns, lenient parameters), observed parameters are reviewable suggestions, not frozen contracts — a suite's current usage should not silently constrain every future caller. (Two limits: same-name nested `let`s are last-wins, and `before` / `around` hooks are not consulted.)
- **Method types → tests**: Once signatures land in `sig/`, `rigor check` (and `rigor-rspec`) checks `subject` / `let` bodies and matchers against real return types, sharpening the next `sig-gen` run.

## Diagnostics — a side effect vs the main product

TypeProf reports errors as a noisy byproduct of abstract interpretation, not a curated linter. Rigor inverts this: the diagnostic stream *is* the product, governed by a no-false-positives discipline ([Chapter 8](08-understanding-errors.md)). Expect `rigor check lib` to output a small set of provably wrong places rather than a transcript of types found (use `rigor sig-gen --print` for that).

## Invocation

| TypeProf | Rigor |
| --- | --- |
| `typeprof app.rb` | `rigor sig-gen --print lib/app.rb` (RBS) / `rigor check lib` (bugs) |
| `typeprof -I sig app.rb` | `signature_paths:` in `.rigor.yml` (auto-detected) |
| `typeprof --lsp` | `rigor lsp` |
| harness file to drive call-site inference | not needed — local inference per method |
| core/stdlib RBS loaded automatically | catalog of core/stdlib types loaded automatically |

Both tools read gem RBS via `rbs-collection`, the same mechanism Steep uses.

## What differs — and a coexistence / migration pattern

- **TypeProf has**: call-site parameter inference, inter-procedural body interpretation on small self-contained programs, and first-class prototype generation.
- **Rigor has**: value-predicate refinement carriers, pure-method constant folding, curated low-noise diagnostics, whole-codebase caching, `RBS::Extended` directives, and plugins (`rigor-sorbet`, Rails narrowing, `dynamic_return`).

The two compose naturally: bootstrap with `typeprof` if desired, run `rigor check lib` for the provable-bug gate, switch RBS generation to `rigor sig-gen --diff` (which respects `tighter-return` and never clobbers hand-tightened parameters), and optionally layer `RBS::Extended` (`%a{rigor:v1:…}`) directives on top — TypeProf ignores them as comments, while Rigor reads them as refinement directives. When their RBS disagrees (TypeProf inferring a narrower parameter from a call site while Rigor leaves it `untyped`), write the narrower parameter into `sig/` if you want both tools to honour it.

## What's next

- [Chapter 11 — Generating RBS with `rigor sig-gen`](11-sig-gen.md) — Rigor's RBS generator and its no-overwrite classification.
- [Chapter 8 — Understanding errors](08-understanding-errors.md) — the provable-bug diagnostic gate.

Sibling appendices: [Steep](appendix-steep.md), [TypeScript](appendix-typescript.md), [PHPStan](appendix-phpstan.md), [mypy](appendix-mypy.md), [Java / C#](appendix-java-csharp.md), [Rust](appendix-rust.md), [Go](appendix-go.md), and [Elixir](appendix-elixir.md).
