# A class variable or global only a retrying rescue clause introduces stays unbound

- **PR:** [#4296](https://github.com/rigortype/rigor/pull/4296)
- **Issue:** [#1283](https://github.com/rigortype/rigor/issues/1283)
- **Class:** open-choice
- **Precedent:** none — sets one
- **Decided:** 2026-12-25

## Background

The issue suggested deciding the first-entry value of a class variable or global that a retrying clause introduces the way an instance variable's is decided, which binds the clause's rebind alone on the re-entry. Applied to globals, that rule reports `flow.always-truthy-condition` on the `if` in `begin; puts "y" if $intro; work; rescue; $intro, $x = 1, 2; retry; end`, while Ruby takes the branch both ways. Nothing is reported there today.

## Options and trade-offs

- **Leave the name unbound.** It reads `Dynamic[top]`, as before the change. No type is stated for it.
- **`nil | rebind`, the local's rule.** States a type, but claims the variable was never set before the `begin`, which another method or file may have done.
- **The rebind alone, the instance-variable rule.** Matches the issue's wording, but claims the variable already holds that value on the first entry, and reports the example above.

## Decision

The name stays unbound. What the rest of the program left in it is not known on the first entry, and a wrong claim there is a false positive on correct code. Instance variables keep their rule.

## To undo

To take the instance-variable rule, in `lib/rigor/inference/statement_evaluator.rb`: make `retry_leaves_unbound?` return `widening.edge.body_writes.include?(name)` alone, and in `retry_widened_type` change `return rebind if current.nil? && kind == :ivar` to `kind != :local`. Three examples under `retry-edge widening` then fail and are to be removed: the two "only the retrying arm introduces unbound" ones and the multiple-assignment one.
