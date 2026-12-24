# A block's accumulator leaves the receiver's literals alone only when the receiver's elements are immutable

- **PR:** [#4271](https://github.com/rigortype/rigor/pull/4271)
- **Issue:** [#4226](https://github.com/rigortype/rigor/issues/4226)
- **Class:** scope
- **Precedent:** none — sets one
- **Decided:** 2026-12-25

## Background

The issue asked that a mutation through a fresh accumulator not widen the receiver's elements. An accumulator may hold
those elements and hand them out later, also after the call (`r = xs.each_with_object([]) { |x, acc| acc << x }`, then
`r.first << "b"`), and the engine has no alias analysis that would see that.

## Options and trade-offs

- **Exempt any new accumulator.** Keeps the most literals, but a mutable element stored in it and mutated later keeps a
  literal the program no longer holds.
- **Exempt it only where every element of the receiver is of an immutable class.** Covers the reported shapes (Symbol
  elements). A String or Array element still widens.
- **Prove that no stored value is an element.** Needs an analysis of every value the block stores.

## Decision

The second. The issue settled that doubt widens, since a lost literal is cheaper than a stale one. The index of
`each_with_index` / `with_index` has no such condition.

## To undo

Drop `immutable_elements?` in `Inference::BlockParameterOrigin`. Its two "mutable element" examples then fail.
