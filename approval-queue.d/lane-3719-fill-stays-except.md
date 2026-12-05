# Array#fill stays out of the emptiness witness's keepers, as an except: whose reason is now that it runs code that can empty the receiver

- **PR:** [#3744](https://github.com/rigortype/rigor/pull/3744)
- **Issue:** [#3719](https://github.com/rigortype/rigor/issues/3719)
- **Class:** scope
- **Precedent:** [ADR-135](../docs/adr/135-mutable-value-floor.md)
- **Decided:** 2026-12-06

## Background

135-S1 recorded `fill` as a row of `RefinementMutation::EMPTY_PRESERVING`'s query (`empties: false`) that the
legacy list lacks, and #3719 listed it as a correction: keep the `non-empty-array` witness across `fill`. Its own write
never empties the receiver, but its block and an argument it converts with `to_int` run the program's code:
`a.fill { a.clear; 0 }` and `a.fill(0, o)`, with `o.to_int` clearing `a`, both leave `a` empty in Ruby 4.0.5.

## Options and trade-offs

- Add `fill`, and drop the witness when a block or a converted argument can reach the receiver. #3744 tried this
  over two review rounds; each found another holder (an instance variable, a local handed on or captured) the
  reachability reading missed.
- Keep `fill` out, so the witness ends at every `fill`. A precision loss on `return if ys.empty?; ys.fill(0)`,
  and no false report.

## Decision

The second, the escalated reviewer's conservative cut in #3744. The `except:` stays with the reason corrected;
the old one said `fill` cannot empty the receiver, which CRuby refutes. #3719's other seven divergences are settled
in #3744; this one stays a recorded disagreement until the table has a reader of the code a call runs.

## To undo

Nothing depends on it. Adding `fill` back needs a callback reader that proves the block and the converted
arguments cannot reach the receiver, with the round-2 repros of #3744 as its silent pins.
