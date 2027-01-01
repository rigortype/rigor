# A variable written in an operand the engine only types keeps its type, and only the reports are held back

- **PR:** [#4503](https://github.com/rigortype/rigor/pull/4503)
- **Issue:** [#4303](https://github.com/rigortype/rigor/issues/4303)
- **Class:** open-choice
- **Precedent:** [ADR-5](../docs/adr/5-robustness-principle.md)
- **Decided:** 2027-01-01

## Background

In `x = nil; o.count += (x = 1); x + 1` the write runs, but the evaluator only types that operand, so `x` still reads `nil` and the call was reported. A write in the exception list of a `rescue` clause did the same. The issue asks for both to be evaluated in order. [#4484](https://github.com/rigortype/rigor/pull/4484), itself waiting for ratification, had just met the same gap for Hash and Array slots and marked the slot instead.

## Options and trade-offs

- **Evaluate the operands.** The type becomes right and true reports come back. The operand is typed a second time, later operands are typed from another scope, and each type that changes can add a report on a correct program.
- **Keep the type and mark the variable.** No type or message changes, and no report can be added. The displayed type stays wrong, and true reports on the variable are lost from the start of the expression or loop that holds the write until the next write the engine evaluates.

Two smaller choices follow from the second:

- **Which rules decline.** The mark stopped the three call rules only. `x = 0; c.n += (x = 5); 10 / x` was then still reported as always raising. It now stops the same rules as the mark for a variable a loop rebinds, for slots too.
- **Loops.** The mark is set at the head of a `while`, `until` or `for` whose body holds such a write, since the next pass reads what it wrote. Without that, a use above the write in the body is reported.

## Decision

The second: a false report on a correct program outranks a lost true one (ADR-5). The fit is close; the difference from evaluating is that the issue's own acceptance (the written value is read) is given up, so the issue stays open.

## To undo

Revert the merge. Once [#4502](https://github.com/rigortype/rigor/pull/4502) is in, keep `VALUE_RULES` in `report_doubt.rb`, which its `:element` row uses, and set only the `:typed` row back. `:typed` then goes back to the three call rules, and slots written in a constant's value, a splat test of a `when` or an exception list are reported on again.
