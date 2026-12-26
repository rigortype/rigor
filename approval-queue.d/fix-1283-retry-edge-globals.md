# A class variable or global crosses the retry edge floored, and one only the clause introduces stays unbound

- **PR:** [#4296](https://github.com/rigortype/rigor/pull/4296)
- **Issue:** [#1283](https://github.com/rigortype/rigor/issues/1283)
- **Class:** open-choice
- **Precedent:** none — sets one
- **Decided:** 2026-12-25

## Background

Two choices the issue leaves open. It suggests carrying a class variable's or global's rebinds across the `retry` edge as a local's are, and deciding the first-entry value of a name a retrying clause introduces the way an instance variable's is decided.

## Options and trade-offs

A class variable or global that crosses the edge, from the body or a retrying clause:

- **A joined type** (`Integer` for a counter). Needs a proof that the retrying clause writes no global. A clause can run project code the engine does not see (a `===`, a conversion of an argument, a replaced core method), and each such route gave a false `flow.always-truthy-condition`.
- **The floor** (`0 | Dynamic[top]`). No proof needed. The `Integer` of a counter is lost, whether the body or only the clause writes it, and a true report on it with it.

The name a retrying clause introduces:

- **Unbound**, reading `Dynamic[top]`, as before the change. No type is stated.
- **`nil | rebind`**, the local's rule. Claims the variable was never set before the `begin`.
- **The rebind alone**, the instance-variable rule. Claims the variable already holds that value and omits the `nil` of the first entry. Without the floor it reports on `puts "y" if $intro` in `begin; puts "y" if $intro; work; rescue; $intro, $x = 1, 2; retry; end`, which Ruby takes both ways; the floor silences that report.

## Decision

The floor, and the name stays unbound. A wrong claim in either place is a false positive on correct code. Revisit when #3779 gives a total predicate.

The report the floor adds (`pad = nil; pad = 2 if $st; puts(pad + 1)` in a retried body) is not part of this entry. The maintainer accepted it as a known limit on 2026-12-26, recorded on the pull request.

Two further kinds of added report are not decided here. They are before the maintainer, with the same question for other pull requests:

- **A guard that cannot hold.** `$g = 0; begin; case $g when String then $g.shout; end; $g += 1; raise "boom" if $g < 3; rescue; retry; end` reports `shout`, and a method declared to return `Integer` that answers `r`, after `r = 1; r = $s if $s.is_a?(String)`, reports its return type.
- **An unknown value as the argument of a search.** `i = [1, 2, 3].find { |v| v == $want }; puts i + 1` in a retried body reports a possible `nil`, and so does `"a/b-c".index($sep)`.

## To undo

For the joined type, once a total "this code writes no global" predicate exists, remove the `retry_floored` call in `absorb_retry_kind_rebinds` and stop a retried clause's floored class variables and globals from joining the entry. For the instance-variable rule, in `lib/rigor/inference/statement_evaluator.rb`: make `retry_leaves_unbound?` return `widening.edge.body_writes.include?(name)` alone, and in `retry_widened_type` change `return rebind if current.nil? && kind == :ivar` to `kind != :local`; the two "introduces unbound" examples under `retry-edge widening` then fail.
