# A name only a failing `in` guard binds reads `Dynamic[top]` in the next clause, not unbound and not `nil`

- **PR:** [#4327](https://github.com/rigortype/rigor/pull/4327)
- **Issue:** [#1501](https://github.com/rigortype/rigor/issues/1501)
- **Class:** open-choice
- **Precedent:** none — sets one
- **Decided:** 2026-12-25

## Background

A guarded `in` clause now binds the pattern's names, and the guard's writes, in its body. The design of the change joined the path where the pattern did not match with the guard's failing edge by `Scope#join`, which drops a name only one side binds. The join after the `case` then added `nil` for that name, because the body binds it and the `else` did not. `case 1; in x if v then 1; else 2; end; x.succ` runs, and reported `call.possible-nil-receiver`.

## Options and trade-offs

- **Drop the name (the design's rule).** True to "a local unbound at the clause's entry stays unbound", but it reports on programs where the pattern cannot fail.
- **Nil-inject the next clause.** Ruby's answer for the pattern-failed path, but it reports `y + 1` in a later `in Integer then y + 1` arm that only runs when `y` is bound.
- **Bind the name to `Dynamic[top]` in the next clause.** It reads there as it did before the change, and the join after the `case` adds no `nil`. A `nil` that does arrive on the pattern-failed path is not reported.

## Decision

The third. It departs from the design note and from Ruby's literal semantics only in the direction that withholds a report, and that report is not made today either.

## To undo

Remove the fold over `guard_failed.locals.keys - entry.locals.keys` in `InClauseScopes.after_guard_failed`, and the matching sentences of `docs/type-specification/control-flow-analysis.md`. The examples under "adds no `nil` for a name only the pattern or the guard binds" then fail.
