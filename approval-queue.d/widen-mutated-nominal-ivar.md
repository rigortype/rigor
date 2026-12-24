# A typed Array or Set ivar another method stores into has untyped elements, unless its element type lists values

- **PR:** [#4197](https://github.com/rigortype/rigor/pull/4197)
- **Issue:** [#2426](https://github.com/rigortype/rigor/issues/2426)
- **Class:** open-choice
- **Precedent:** [#2677](https://github.com/rigortype/rigor/pull/2677)
- **Decided:** 2026-12-24

## Background

After `@a = ARGV.dup` in one method and `@a << 1` in another, every other method read `Array[String]`, and correct code
such as `@a.last.abs` was reported. The issue asked for a wider type and left open which one. Four review rounds showed
what each choice reports on correct code.

## Options and trade-offs

- **Join the stored type** (`Array[Integer | String]`). Precise, but a value test (`when "end"`, `next if x == -1`,
  `grep(String)`) does not narrow the joined class away, so correct code behind such a test was reported.
- **Make the element untyped.** Nothing reports on it. Real mistakes on the element go silent, `sig-gen` prints
  `Array[untyped]`, and a `case` over it has a `nil` arm, which #4214 withholds.
- **Make it untyped for every element type.** A lookup keyed by a listed value (`LABELS[op]` with `op: :add | :sub`)
  loses its proof and its `nil` is reported on correct code.

## Decision

Untyped, only when a store is not a scalar literal the element type covers, and only for an element made of classes.
#2677 took the same trade for locals: a mutation the type cannot describe floors it, at a precision cost. An element that
lists values keeps the behaviour it had, and #4218 tracks it.

## To undo

Revert the PR: `ClassIvarIndex` then reads the seeds without `ElementStoreFloor`.
