# A guarded `in` clause reads its captures, and each local its guard changes, as `Dynamic[top]`

- **PR:** [#4327](https://github.com/rigortype/rigor/pull/4327)
- **Issue:** [#1501](https://github.com/rigortype/rigor/issues/1501)
- **Class:** open-choice
- **Precedent:** none — sets one
- **Decided:** 2026-12-26

## Background

A guarded `in` clause bound none of its pattern's names and never evaluated its guard, so the names read as unbound, or as what they held before the `case`. Evaluating the clause needs two answers the issues do not give: what type a capture has, and what the next clause and the `else` know about a local after a guard that failed.

## Options and trade-offs

- **The pattern's own type for a capture.** The most precise. It added errors on correct programs: a capture over a range, lambda or literal pattern takes the pattern's type ([#4344](https://github.com/rigortype/rigor/issues/4344)), and `respond_to?` does not narrow it ([#4345](https://github.com/rigortype/rigor/issues/4345)).
- **`Dynamic` over the pattern's type.** Tried. Some operators read through the wrapper, so `case nil; in x if !x` gained a `flow.always-truthy-condition` report.
- **`Dynamic[top]`.** What an unbound name read as before. No report on a capture, right or wrong.
- **Past the guard, the union of the entry value and the value on the failing edge.** Carries a `nil` a failing guard wrote into later clauses, and reported correct programs.
- **Past the guard, `Dynamic[top]` for each local the pattern bound or the guard wrote.** Reports nothing on them.

## Decision

`Dynamic[top]` in both places. A patch release should correct the stale reading and not state a type the engine did not state before. A local the guard only narrows keeps its entry type.

## Revisit when

A capture can take the pattern's type, which needs [#4344](https://github.com/rigortype/rigor/issues/4344) and [#4345](https://github.com/rigortype/rigor/issues/4345).

## To undo

For the captures: pass `guarded: false` in `InClauseScopes.of`, and drop the first bullet of the rule in `docs/type-specification/control-flow-analysis.md` and the `guarded:` sentence in `docs/internal-spec/inference-engine.md`. For the next clause: remove the fold over `changed` in `InClauseScopes.after_guard_failed`, and the matching sentences in both documents. Each revert was applied to a scratch copy of the tree and the spec run.

Passing `guarded: false` fails these examples of `spec/rigor/inference/statement_evaluator/in_clause_scopes_spec.rb`:

- "types the body with the captures"
- "reads a capture of an always-matching pattern after the `case`"
- "reads a capture of a literal subject after the `case`"
- "does not report a call on a capture of a range, a lambda or a literal pattern"
- "does not report a call the guard asked `respond_to?` about"
- "does not fold a guard on a captured name, though the fold would be true"

Removing the fold fails these:

- "reads a local the guard wrote as untyped in the `else`"
- "reads a local the pattern bound as untyped in the `else`, whatever it held before"
- "reads a capture of an always-matching pattern after the `case`"
- "reads a guard's write after the `case`"
- "reads a capture of a literal subject after the `case`"
- "does not report a `nil` a failing guard wrote, in a later arm, the `else` or after the `case`"
- "gives up the report for a `nil` a failing guard wrote"
