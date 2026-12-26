# Two gates record the syntactic floor of a raise edge: a producer row, and two run-point rows from `stale` to `withheld`

- **PR:** [#4350](https://github.com/rigortype/rigor/pull/4350)
- **Issue:** [#3106](https://github.com/rigortype/rigor/issues/3106)
- **Class:** gate-row
- **Precedent:** [#3884](https://github.com/rigortype/rigor/pull/3884)
- **Decided:** 2026-12-26

## Background

`Inference::UnshownWrites` lists what the code before a `rescue` or `ensure` clause writes by syntax, so that a write no raise source shows floors at the clause's entry. Its walk stops at a `def`, `class`, `module` or singleton-class body, and the producer tripwire records each scope that names those nodes. The floor also changes the two run-point rows `cb-lambda-parameter-default` and `cb-arrow-parameter-default`, pinned `stale(#1240)`: a lambda's parameter default writes a captured local and a `rescue` clause reads it. The engine dumped `nil` where Ruby holds `"s"`, and dumps `Dynamic[top]` now.

## Options and trade-offs

- **Drop the walk's boundary.** No producer row, but a nested `def` that writes an attribute then floors a fact the frame never lost (`raise_sources_spec.rb`, G5).
- **Spell the boundary so that the tripwire does not see it.** No row, and a gate that no longer says what it guards.
- **Record both.** Two producer entries whose reason says they derive no declaration context, and two rows that withhold instead of answering wrong.

## Decision

Record both. The rows are `withheld(clause-entry-floor)`, whose registry text now names the syntactic floor, and [#1240](https://github.com/rigortype/rigor/issues/1240) leaves `registry.yml` and `required_sources` with these two rows, the last `stale` rows that cited it. The issue stays open: its other readers are not raise edges. #3884 re-pinned `stale` run-point rows to a withholding rule in the same way; `ClauseWidening` and `ExitedArmLocals` have producer entries of the same shape ([#4091](https://github.com/rigortype/rigor/pull/4091)).

## To undo

Take out the syntactic floor as this pull request's other entry describes. The two producer entries go with `unshown_writes.rb`, the two rows return to `stale(#1240)` with the dump `nil`, and #1240 returns to `registry.yml` and `required_sources`.
