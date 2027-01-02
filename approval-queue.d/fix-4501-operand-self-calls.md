# Past a self-call in another call's operands, a variable bound to `nil` becomes untyped when the callee is seen to assign it, and no other variable changes

- **PR:** [#4507](https://github.com/rigortype/rigor/pull/4507)
- **Issue:** [#4501](https://github.com/rigortype/rigor/issues/4501)
- **Class:** open-choice
- **Precedent:** none — sets one
- **Decided:** 2027-01-02

## Background

The issue reports a false `undefined method 'upcase' for nil` on `@x = nil; $stdout.puts(reset); @x.upcase`, where `reset` assigns `@x`. It does not say what the variable becomes instead, or what happens when Rigor cannot prove what the callee writes, which is the usual case.

## Options and trade-offs

- **Widen to all the types the class gives the variable, as the bare statement `reset` does.** Operand calls are everywhere, and a method's return type passes the added types on. Review reproduced new false `def.return-type-mismatch` reports with every version of this, even when only a `nil` variable the callee really assigns was widened.
- **Make the variable untyped, only when it is `nil` and a callee is seen or proven to assign it.** None of those reports appears, and true `nil` reports past an unrelated call (`@buf = nil; logger.info("x"); @buf.size`) stay. One new kind of report does appear: the `nil` is no longer certain, so after `$stdout.puts(check(1))`, `text = @error.nil? ? "ok" : nil; text.upcase` is reported for its second branch when `check` may assign `@error`, as `master` does after the statement `check(1)`. Some certain `nil` reports are lost, for example when the callee puts the `nil` back after its write. A variable holding another type keeps it, so `@x = 0; $stdout.puts(reset); @x.upcase` is still reported falsely, as on `master`. So is a write Rigor does not see, through an `attr_writer` for example.
- **Join the types the callee stores.** The most precise. It needs the work [#2471](https://github.com/rigortype/rigor/issues/2471) tracks.

## Decision

The second. The maintainer chose it on 2027-01-02, after the escalated review rejected the first. [#4577](https://github.com/rigortype/rigor/issues/4577) tracks the reports that stay.

## To undo

Remove `lib/rigor/inference/operand_ivar_rewrites.rb` with its two calls in `statement_evaluator.rb`, its spec, and the #4501 paragraph of `control-flow-analysis.md`.
