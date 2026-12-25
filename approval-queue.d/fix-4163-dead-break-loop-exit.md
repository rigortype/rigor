# Past an endless loop with a `break` that records no scope, every name the loop writes reads untyped

- **PR:** [#4270](https://github.com/rigortype/rigor/pull/4270)
- **Issue:** [#4163](https://github.com/rigortype/rigor/issues/4163)
- **Class:** open-choice
- **Precedent:** [#4098](https://github.com/rigortype/rigor/pull/4098)
- **Decided:** 2026-12-25

## Background

A `break` the engine proves dead, or types without evaluating, records no scope. When the proof is wrong (a
flag a called method sets) the loop leaves with values no arm shows, and the continuation reports on a program
Ruby runs. The exit function cannot tell such a `break` from one that really is dead.

## Options and trade-offs

- Read the written names as `Dynamic[top]` past any such `break`. The issue's false positive and its flag and
  operand forms go away. The floor also fires where the `break` really is dead (`break if false`, a constant
  flag, `break if chunk.nil?` on a value that is never `nil`), and the base's correct reports after those
  loops are lost: `condition is always truthy` on `unless y`, `undefined method` on `n.upcase`. The
  independent review found no loop in concurrent-ruby or mail that the floor changes.
- Keep the arms' union, or the continuation's join. Exact where the `break` is dead, and wrong wherever the
  engine misread the flag.

## Decision

Untyped. False positives outrank precision, and the two cases cannot be told apart here. The `loop do` form's
answer is the model: #4098 keeps its floor past a `break`. Precision returns when a call's write to the flag
is tracked ([#2244](https://github.com/rigortype/rigor/issues/2244),
[#3123](https://github.com/rigortype/rigor/issues/3123)) or such a `break` records its scope.

## To undo

Revert #4270's merge, which restores the arms' union and the `drop_nil` guard and leaves #4264's floor for a
`break` in an `ensure`. Done on the branch with `git revert --no-commit` over the PR's commits: the issue's
program (a stop-flag `break`, a write, then `break if done?`) reports `condition is always truthy` again, and
the loop fixtures pass at their reverted contents.
