# WD3's same-class-call proof credits the read-before-write gate, at parity with a direct constructor write

- **PR:** [#4019](https://github.com/rigortype/rigor/pull/4019)
- **Issue:** [#4011](https://github.com/rigortype/rigor/issues/4011)
- **Class:** open-choice
- **Precedent:** [#2199](https://github.com/rigortype/rigor/pull/2199)
- **Decided:** 2026-12-17

## Background

Issue #4011 asked for a census of whether per-construction-path ivar typing (after the Truffle object storage model) would remove a declaration-sourced `nil` on correct code, and allowed no new finding. The census found no class on the ADR-58 corpora, Redmine or Rigor's own `lib` that builds instances outside `initialize`, so the per-path axis is recorded as a null result. It found a WD3 gap instead: `def initialize = reset` beside `def reset = @n = 0` read `0?`, while `def initialize = @n = 0` read `0`.

## Options and trade-offs

- **Record the null result and close.** No behaviour change; the 26 entries that carry a `nil` the constructor rules out keep it.
- **Credit WD3's proof in the read-before-write gate (taken).** Removes those `nil`s, changing no diagnostic row on the corpora. Dropping a seed `nil` also takes away what silenced `call.undefined-method` and `flow.always-truthy-condition` on a narrowed read, so the issue's "never a new finding" cannot hold for any credit: the call-side class now reports where the direct-write class already does.
- **Credit only where no new row is possible.** No such rule exists short of keeping the `nil`, since any non-nil field can feed those two rules.

## Decision

The credit, held to parity with a direct constructor write, and withheld where a credited call differs from one: when code that runs during construction (a statement of `initialize` up to the assigning call, or a same-class method those statements reach, the callee included) reads the ivar before writing it or runs `super`, `yield`, a reflective self call, hands `self` on, or calls a method the class's own defs do not answer; when `initialize` or such a callee is a possible def; when a reached name is redefined other than by `def`; and when the owner is a module, or the file names the class as a constant anywhere but its own header, or its body prepends a module. The first review round found the read case: `def reset = (log(@count) if @count; @count = 0)`, called from `initialize`, sees `nil` on its first run, and the credit had folded the guard always-truthy. The precedent is #2199 (ADR-58's 2026-10-21 "parity with a literal write" amendment, ratified): a credited write is held to what `@x = v` in `initialize` already gets, and no further. What one file cannot show remains beyond a direct write: a subclass, reopening, prepended module or redefinition in another file that replaces the credited callee without the write is not seen, as WD3 already leaves it for the transient-nil elision. The direct-write gate's own construction-time gaps are pre-existing and filed as #4022 (reads before the write) and #4024 (a conditional `initialize`).

## To undo

Remove `lib/rigor/inference/scope_indexer/ctor_call_credit.rb` and its call in `build_class_ivar_index` (`class_ivar_index.rb`, which also passes the def table to `build_method_assign_effects`), the paragraph in `docs/internal-spec/inference-engine.md`, and the amendment's decision paragraphs in ADR-58; drop `ctor_call_credit_spec.rb` and flip the specs in `class_ivar_index_spec.rb` and `spec/integration/ctor_call_definite_assignment_spec.rb`. The census tool and note stand on their own.
