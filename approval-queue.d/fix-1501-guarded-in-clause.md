# A guarded `in` clause leaves the names its pattern binds, and the locals its guard changes, out of the scope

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
- **A capture bound to `Dynamic[top]`.** Tried. A guard narrows a bound name, so `in code if (200..299) === code then code.succ` was reported.
- **The name left out of the scope.** No guard narrows it and no call on it is reported. It has to be bound again where the clauses meet, or the join adds `nil`.
- **Past the guard, the union of the entry value and the value on the failing edge.** Carries a `nil` a failing guard wrote into later clauses, and reported correct programs.

## Decision

The names are left out of the guard, the body, the next clause and the `else`, and read `Dynamic[top]` after the `case`. A patch release should correct the stale reading and not state a type the engine did not state before. A local the guard only narrows keeps its binding.

One kind of report is left and is not decided here: an unknown name used as a condition lets a possible `nil` through, as in `n = 5; case v; in Integer => n if n > 0 then k = 1 if n; k + 1; else 0; end`.

Revisit when a capture can take the pattern's type. That needs [#4344](https://github.com/rigortype/rigor/issues/4344) and [#4345](https://github.com/rigortype/rigor/issues/4345).

## To undo

For the captures: in `InClauseScopes.of`, treat a guarded clause as the unguarded one up to the guard, by binding with `PatternBindings.apply_in_pattern_bindings` in place of `without(matched, captured)` and taking `captured` out of `unknown`; then drop the first bullet of the rule in `docs/type-specification/control-flow-analysis.md` and the unbinding sentence in `docs/internal-spec/inference-engine.md`. For the next clause: take `changed_by_guard` out of `unknown`, and drop the second bullet of the rule. `Scope#without_local` and `InClauseScopes.rebind_unknown` go when both do. Each revert was applied and the spec run: 11 examples fail for the first and 5 for the second, each of which pins the choice.
