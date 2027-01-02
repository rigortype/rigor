# Past a self-call in another call's operands, a variable that is not `nil` keeps its type unless the callee is seen to assign it

- **PR:** [#4507](https://github.com/rigortype/rigor/pull/4507)
- **Issue:** [#4501](https://github.com/rigortype/rigor/issues/4501)
- **Class:** open-choice
- **Precedent:** none — sets one
- **Decided:** 2027-01-02

## Background

The issue reports a false `undefined method 'upcase' for nil` on `@x = nil; $stdout.puts(reset); @x.upcase`, where `reset` assigns `@x`. Such a call now forgets the old value, as the bare statement `reset` does. The issue does not say what every other variable becomes when Rigor cannot prove what the callee writes, which is the usual case.

## Options and trade-offs

- **Widen every variable to all the types the class gives it, as the bare statement does.** Simplest and consistent. But operand calls are everywhere, and a method's return type passes the added types on: `@io = StringIO.new; @io.puts(header); @io` became `File | StringIO`, and `@rows = []; @rows.concat(build); @rows` became possibly `nil`. Review reproduced both as new false reports.
- **Widen only a variable bound to `nil`, or one the callee is seen or proven to assign.** Those false reports go away. A write Rigor does not see, through an `attr_writer` for example, leaves the old type, as on `master`.
- **Change nothing but the proven cases.** Most callees are not proven, so most programs like the issue's would still report.

## Decision

The second. A variable known not to be `nil` also never gains a `nil` from such a call. A condition on a variable left this way is no longer reported as always true or always false, since its value is not proven. That drops a few such reports, and none in the nine projects compared. `yield`, `super` and a proc's call in the operands widen as before.

The mark that does this is read in one new place, so `operand_ivar_rewrites.rb` is also listed among the readers in `spec/rigor/inference/certainty_gate_spec.rb`. It carries the mark on and judges nothing.

[#2471](https://github.com/rigortype/rigor/issues/2471) tracks the same over-widening for the bare statement.

## To undo

Make `OperandIvarRewrites.unshown` in `lib/rigor/inference/operand_ivar_rewrites.rb` answer an empty set, and drop the matching examples and the sentence in `control-flow-analysis.md`. Every variable then widens as past a bare statement.
