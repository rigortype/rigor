# A block's accumulator leaves the receiver's literals alone only when the block is closed over it

- **PR:** [#4271](https://github.com/rigortype/rigor/pull/4271)
- **Issue:** [#4226](https://github.com/rigortype/rigor/issues/4226)
- **Class:** scope
- **Precedent:** none — sets one
- **Decided:** 2026-12-25

## Background

The issue asked that a mutation through a fresh accumulator not widen the receiver's elements. The old widening on any
accumulator mutation also covered every way the accumulator can come to hold the receiver: an alias of another type,
a method answering it, a local filled before the call. The first head of the change tested for those one by one, and
review found routes it missed.

## Options and trade-offs

- **Test each route to the receiver.** Keeps the most literals, but any route the list misses keeps a literal the
  program no longer holds.
- **Exempt only a closed block.** The rule lists what the block may contain, so an unlisted form widens. The initial
  value is a new empty object written at the call, the receiver's elements are of classes nothing mutates, and the
  block calls only core methods that write nothing. Common shapes stay widened: a call on `self`, the grouping idiom
  `(h[k] ||= []) << x`, a memo held in a local, a test such as `acc.include?(x)`.
- **Alias analysis.** Would keep more, and is a much larger change.

## Decision

The second. The issue settled that doubt widens, since a lost literal is cheaper than a stale one, and the issue's own
program stays exempt. The index of `each_with_index` / `with_index` has its own, narrower condition.

## To undo

In `Inference::BlockParameterOrigin#memo_parameter`, answer `[param]` without building `ClosedBlock`. The "still
widens" examples for the routes in `spec/rigor/inference/block_element_parameter_widening_spec.rb` then fail. The
rest of `closed_block.rb` can go with it, except `immutable_value?` and `self_returning?`, which the same module
reads.
