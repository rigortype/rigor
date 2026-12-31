# A global or class variable a loop writes keeps its type, and reports over it are withheld

- **PR:** [#4491](https://github.com/rigortype/rigor/pull/4491)
- **Issue:** [#2244](https://github.com/rigortype/rigor/issues/2244)
- **Class:** open-choice
- **Precedent:** [ADR-101](../docs/adr/101-optimistic-carrier-branch-elision.md)
- **Decided:** 2026-12-31

## Background

`$n = 0; r = while true; $n += 1; break $n if $n > 2; end; r + 1` is reported as calling `+` on `nil`, where Ruby answers 4. The loop fixpoint follows locals and instance variables only, so a global or class variable the loop writes is judged by its value before the loop. The issue asks for the type to be carried round.

## Options and trade-offs

- **Carry the names in the fixpoint.** The right type, but a design note on the issue measured new reports with it, which a patch release should not add.
- **Read the names as `Dynamic[top]` in and after the loop.** Changes types, so a test of the unknown value keeps both arms, and a value from an arm the present type closes can then be reported.
- **Keep the type and mark the names.** A mark can only withhold a report. The wrong types stay, among them the inferred return type of a method that returns from such a loop.

The mark needs a trigger. A scan for the write nodes under the loop answers it from the source alone. Marking every bound name instead would lose true reports on names the loop never writes, and counting a `def` in the loop would mark names the loop's own code does not write.

## Decision

The mark, on each name a write node under the loop names. It stands at the loop's head and past the loop, until a write that certainly runs. After a condition that writes the name, it stands only where the type the condition stored holds a literal value, since a type without one, as in `while ($job = queue.shift)`, usually covers every run. It does not where the condition reads what the body rewrites: `while ($pc = v)`, with `v` `nil` before the loop and `v = "s"` in the body, keeps its false report. That is a known limit.

One name is left out: where the type is already that of all the file's writes of it, and the loop writes it by plain assignments alone, no pass can have stored another value. Without that exception the change lost a possible `nil` the suite pins (`return unless $sep; while i < 2; copy = $sep; copy.length; $sep = nil; i += 1; end`, [#1429](https://github.com/rigortype/rigor/issues/1429)).

The price is true reports on such a name: `$x.no_such_method` at the head of a loop that writes `$x`, a possible `nil` a loop that never ran would leave, a comparison past the loop that never holds, and a report on a variable assigned from an expression that merely reads the name (`msg = "n=#{$n}"; msg.no_such`). ADR-101 makes the same trade for a lookup's `nil`: the type stays and the report is withheld.

The issue stays open for the types.

## To undo

Drop the `doubt_written` line in `LoopHeadDoubt.apply` and the calls of `past` and `past_predicate` in `StatementEvaluator`. The reports of master come back, and the examples under "a global or class variable the loop writes" in `spec/rigor/inference/loop_head_doubt_spec.rb` fail.
