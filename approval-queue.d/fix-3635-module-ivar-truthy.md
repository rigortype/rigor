# A module body's ivar writes join only the ivars its module functions write

- **PR:** [#3681](https://github.com/rigortype/rigor/pull/3681)
- **Issue:** [#3635](https://github.com/rigortype/rigor/issues/3635)
- **Class:** open-choice
- **Precedent:** [#3218](https://github.com/rigortype/rigor/pull/3218)
- **Decided:** 2026-12-04

## Background

A module that says `module_function` or `extend self` runs its instance defs on the module object, whose ivars the module body writes. The class ivar census ignored the body's value, so `@done = false` in the body beside `return if @done; @done = true` in a def read `true` and folded always-truthy (#3635). The fix joins the body's writes into the census. Nobody had decided whether a body write may also create an entry for an ivar only the body writes.

## Options and trade-offs

- Join every body write and create entries. This is precise for the module object. But an includer's instance (with `extend self`, or the private copy `module_function` leaves) never sees the body's value, so `@ready = true` alone would fold `return unless @ready` always-truthy on an instance whose `@ready` is nil. The PR measured that new finding on a probe.
- Join only into entries a def's write creates. This silences the reported false positive and adds no new finding. An ivar only the body writes keeps reading `Dynamic[top]`, as it did before.
- Of those, join only the ivars a def that runs on the module object writes: every def under `extend self`, and otherwise the defs `ModuleFunctionState`'s singleton reading covers (a bare `module_function` region, `module_function def x`, `module_function :x`). Review of the first version found that a body-wide match widened a def that is no module function, so `def get = @x` declared `() -> Integer` read `"a" | 1` and reported `def.return-type-mismatch` on correct code.

## Decision

Join only into existing entries, and only for the ivars a module function (or, under `extend self`, any def) writes. False positives outrank precision (ADR-5). The precedent is #3218's join-only rule for class-body cvar writes, where a body-only seed would have been a precise type where Ruby's value is not.

## To undo

Drop the `entries.key?` filter in `ClassIvarIndex.join_self_extended_body_writes` (and, for the per-def scope, the `ivars.include?` filter fed by `module_object_def_ivars`), and update the "seeds none a def leaves alone" and "joins nothing when the def is no module function" examples in `class_ivar_index_spec.rb` and the paragraph in `docs/internal-spec/inference-engine.md`. Nothing depends on the decision yet.
