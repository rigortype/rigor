# The closed enum of taint causes gains `unevaluated-call`

- **PR:** [#4453](https://github.com/rigortype/rigor/pull/4453)
- **Issue:** [#4441](https://github.com/rigortype/rigor/issues/4441)
- **Class:** open-choice
- **Precedent:** none — sets one
- **Decided:** 2026-12-31

## Background

`rigor effects` marks a method exhaustive when it could follow every call. A call the typer never types, such as one in a branch Rigor folds away or in a `return` value, left no record, and the method still read exhaustive. The issue suggested a taint for such a call. A taint needs a cause, the list of causes is closed in `docs/type-specification/effect-labels.md`, and none of them described this state.

## Options and trade-offs

- **A new cause, `unevaluated-call`.** The report says why the method is not exhaustive, and the count shows how much #4448 would win back. The list grows by one, and committed snapshots may show `exhaustive → not` after an upgrade.
- **Reuse `dynamic-receiver`.** The list stays as it is. The report would say the receiver was untyped, which sends the reader to add a type that changes nothing.
- **Type the missing expressions instead.** It would recover the effects themselves. It costs analysis time and may change diagnostics, and a branch Rigor folds away would still have no record. It stays open as #4448.

## Decision

The new cause. It adds no label and no diagnostic. In five projects 48 of 3,117 exhaustive methods stop reading exhaustive. `unresolved-super` was added to the same list for the same reason in #446, which is close, but that decision has no approval on record that this one could cite.

## To undo

Remove the cause from `Effects::TaintCause`, its two spec tables, ADR-103 and the manual sentence, and drop the taints in `UnitScan`. Methods with such a call then read exhaustive again. Snapshots that committed the cause need `rigor effects update`.
