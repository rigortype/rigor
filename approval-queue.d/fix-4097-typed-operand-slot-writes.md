# A slot written in an operand the engine only types keeps its narrowing, and only the reports are held back

- **PR:** [#4484](https://github.com/rigortype/rigor/pull/4484)
- **Issue:** [#4097](https://github.com/rigortype/rigor/issues/4097)
- **Class:** open-choice
- **Precedent:** [ADR-5](../docs/adr/5-robustness-principle.md)
- **Decided:** 2026-12-31

## Background

In `h[:k] ||= 0; c.n += (h[:k] = "s"; 1); h[:k].upcase` the write in the attribute's value runs, but the evaluator only types that value, so `h[:k]` still reads `0` and the call was reported. The issue asks for the narrowing to be dropped or joined, as a statement's write does. It did not say what a dropped narrowing costs elsewhere.

## Options and trade-offs

- **Drop or join the narrowing.** The type becomes honest, and true reports on a changed slot come back. Every type computed from the slot changes with it, which can add reports on correct programs.
- **Evaluate the operand.** The most precise, and what [#4481](https://github.com/rigortype/rigor/pull/4481) does for the arguments of `yield` and `super`. For the other operands it types them a second time and moves the scope that later operands are typed from.
- **Keep the type and mark the slot.** No type or message changes, and no report can be added. The displayed type stays wrong, and true reports on the slot are lost from the start of the expression that holds the write.

## Decision

The third: a false report on a correct program outranks a lost true one (ADR-5), and the marks for guarded `in` clauses ([#4327](https://github.com/rigortype/rigor/pull/4327)) and value captures ([#4382](https://github.com/rigortype/rigor/pull/4382)) made the same choice. The fit is close; the difference is that here the stored value is spelled in the source, so an evaluation could one day replace the mark.

## To undo

Revert the merge, but keep the changes to `operand_proof.rb` and `operand_proof_spec.rb`, which fix two crashes of their own, and the fragment of the second. `ReportDoubt`, `DoubtTrigger` and `Scope` call `TypedOperandDoubt` too, so removing the module alone is not enough.
