# A `super` block and a lambda literal's parameter default mark what they write, call reports included

- **PR:** [#4380](https://github.com/rigortype/rigor/pull/4380)
- **Issue:** [#4362](https://github.com/rigortype/rigor/issues/4362)
- **Class:** open-choice
- **Precedent:** none — sets one
- **Decided:** 2026-12-26

## Background

The engine follows neither the body of a `super` block nor a lambda parameter's default, so a variable either writes keeps its old value and rules report on it. The issue did not say whether to give up the type or only stop reporting, nor which rules.

## Options and trade-offs

- Floor the types to `untyped`, as a block on an escaping call gets: it added three rows that master does not make.
- Mark, stopping only conditions and dead clauses: over 75 programs written for this, rows went from 96 to 53. It keeps error-level reports on correct programs such as `x = nil; super { x = "s" }; x.upcase`.
- Mark, stopping the three call rules too: rows went to 17. It withholds 20 more reports that held, all where the write never runs: an uncalled lambda, a default skipped by an argument, a write under `if false`, a parent `super` that does not yield.

## Decision

The mark with the call rules. A false report on a correct program weighs more than a missed one, the lost shapes rest on a write that never runs, and the two cost the same on `lib` and the measured corpora. A `redo` mark declines the same rules, so one rule covers both.

## To undo

Give `unfollowed` an empty row in `DECLINING_RULES` in `Inference::ReportDoubt` to keep the call reports. Removing the mark altogether drops `super_block` and `parameter_defaults` from `Inference::BlockRedoDoubt`, their three call sites in `statement_evaluator.rb` (the default path of `evaluate`, `thread_operand` and `eval_lambda`), the `unfollowed` row, the `body:` keyword of `CapturedLocals.writes` and `content_mutations`, and `unfollowed_write_doubt_spec.rb`.
