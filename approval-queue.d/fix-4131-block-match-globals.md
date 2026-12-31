# A block judged to run no match keeps `String?` and marks the match globals

- **PR:** [#4359](https://github.com/rigortype/rigor/pull/4359)
- **Issue:** [#4131](https://github.com/rigortype/rigor/issues/4131)
- **Class:** open-choice
- **Precedent:** none — sets one
- **Decided:** 2026-12-26

## Background

A block that may run a match only through a `===`, `when` or pin on a variable which cannot hold a Regexp made the match globals read `String?` after the call, so correct code was reported. The judgement rests on inferred types that can be wrong, so keeping the narrowing was not an option.

## Options and trade-offs

1. Read the globals as `Dynamic[top]`, as a judged operator in a statement does. `Dynamic[top]` narrows to any class a guard asks for and is unknown as a condition, so on the probe programs this added 101 rows that `master` does not report, on programs Ruby runs: a method the guarded class lacks in a guard that cannot hold, `def.return-type-mismatch` for the same guard under a declared `String?`, and a possible `nil` receiver after an unknown value used as a condition.
2. Keep `String?` and mark the globals, so that rules decline on a read of one or of a variable bound from it. No type changes, so no row is added: 0 against 101. A report `master` gives that rests on something other than a marked read stays.

Option 2 withholds reports that were true: over a value computed from a marked read (`$1.to_i.upcase` through a variable), and after a later match that another path goes round (a `begin` with a `rescue`, a loop body, one arm of an `if`) or a write of `$~`. Its `def.return-type-mismatch` decline also covers the marks a pattern value leaves ([#4149](https://github.com/rigortype/rigor/issues/4149)), and applies only where the declared type accepts the inferred type without its `nil`.

Under either, the judgement stands aside when the call or its frame forgets for another reason (`gsub`, a closure that may match, operands that may).

## Decision

Option 2.

## To undo

In `MatchRebinding.frame_entry`, return `scope.untyped_match_globals` for an inert entry and `scope.forget_match_globals` otherwise. In `MatchRebinding::Operators`, have `past` return `result` where `held < UNPROVEN`, and have `held_by` answer `NO_MATCH` for a call node where `inert_block?` holds. Seven examples of `spec/integration/block_match_globals_spec.rb` and `spec/rigor/inference/match_rebinding_spec.rb` then fail and move with it.
