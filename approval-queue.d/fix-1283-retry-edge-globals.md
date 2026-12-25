# A class variable or global crosses the retry edge floored, and one only the clause introduces stays unbound

- **PR:** [#4296](https://github.com/rigortype/rigor/pull/4296)
- **Issue:** [#1283](https://github.com/rigortype/rigor/issues/1283)
- **Class:** open-choice
- **Precedent:** none — sets one
- **Decided:** 2026-12-25

## Background

Two choices the issue leaves open. It suggests carrying a class variable's or global's rebinds across the `retry` edge as a local's are, and deciding the first-entry value of a name a retrying clause introduces the way an instance variable's is decided.

## Options and trade-offs

The body's writes at the re-entry:

- **A joined type** (`Integer` for a counter). Needs a proof that the retrying clause writes no global. A clause can run project code the engine does not see (a `===`, a conversion of an argument, a replaced core method), and each such route gave a false `flow.always-truthy-condition`.
- **The floor** (`0 | Dynamic[top]`). No proof needed. The counter's `Integer` is lost, and a true report on it with it.

The name a retrying clause introduces:

- **Unbound**, reading `Dynamic[top]`, as before the change. No type is stated.
- **`nil | rebind`**, the local's rule. Claims the variable was never set before the `begin`.
- **The rebind alone**, the instance-variable rule. Claims the variable already holds that value, and reports on `puts "y" if $intro` in `begin; puts "y" if $intro; work; rescue; $intro, $x = 1, 2; retry; end`, which Ruby takes both ways.

## Decision

The floor, and the name stays unbound. A wrong claim in either place is a false positive on correct code. Revisit when #3779 gives a total predicate.

The report the floor adds (`pad = nil; pad = 2 if $st; puts(pad + 1)` in a retried body) is not part of this entry. The maintainer accepted it as a known limit on 2026-12-26, recorded on the pull request.

## To undo

For the joined type, drop the floor on a retried clause's class variables and globals once a total "this code writes no global" predicate exists. For the instance-variable rule, in `lib/rigor/inference/statement_evaluator.rb`: make `retry_leaves_unbound?` return `widening.edge.body_writes.include?(name)` alone, and in `retry_widened_type` change `return rebind if current.nil? && kind == :ivar` to `kind != :local`; the "introduces unbound" and multiple-assignment examples under `retry-edge widening` then fail.
