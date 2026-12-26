# A capture over a range, lambda, regexp, number or other object literal reads `Dynamic[top]`, whatever the subject is known to be

- **PR:** [#4382](https://github.com/rigortype/rigor/pull/4382)
- **Issue:** [#4344](https://github.com/rigortype/rigor/issues/4344)
- **Class:** open-choice
- **Precedent:** none — sets one
- **Decided:** 2026-12-26

## Background

A capture took the pattern's type, though Ruby binds the matched value. The issue asked for what the subject has when that is known, and `Dynamic[top]` otherwise. This departs from the first half.

## Options and trade-offs

- **The subject's type when it is known, as the issue asked.** The most precise. Measured over 12,064 generated programs, it added 919 reports that master did not make, 380 of them a possible `nil` on a path no value reaches. A subject's type is often wider than the matched value. After `return unless v.is_a?(Numeric)`, `case v; in 1 => n then n.succ` reported `succ` as undefined for `Numeric`, and `in 1.0 => n then n.nan?` did the same for `nan?`. After `return unless v.is_a?(Object)`, `in 1 => n then n + 1` reported `+`.
- **The subject's type only when it is a constant value.** Not measured.
- **`Dynamic[top]` for these patterns.** No report that master did not make, in every set that was measured. A wrong call on such a capture is not reported.

## Decision

These captures read `Dynamic[top]`, and so does an alternation with one such side, since `Dynamic[top] | nil` still reports a possible `nil`. A patch release should not state a type that rejects correct programs. `nil`, `true`, `false`, a Symbol and a String literal, a class pattern, a pinned expression and a constant Range read as before.

Revisit when the engine removes a union member a value pattern cannot match.

## To undo

In `PatternBindings`, pass `capture_pattern_type`'s subject type on to `value_capture_type` and answer it where it is known in place of `Dynamic[top]`, and drop the matching bullet from `docs/type-specification/control-flow-analysis.md` and the sentence from `docs/internal-spec/inference-engine.md`. The examples in `spec/rigor/inference/statement_evaluator/pattern_bindings_value_capture_spec.rb` pin the current reading.
