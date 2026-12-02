# Receiver and argument results are read by method name on any receiver, from a Ruby identity oracle

- **PR:** [#3594](https://github.com/rigortype/rigor/pull/3594)
- **Issue:** [#3540](https://github.com/rigortype/rigor/issues/3540)
- **Class:** open-choice
- **Precedent:** [#2335](https://github.com/rigortype/rigor/issues/2335)
- **Decided:** 2026-12-02

## Background

Issue #3540 asked for the 18 own-class self-returners, the inherited `each_with_index` / `each_slice`, unfrozen
`String#+@`, and three argument-returners to alias their result to the receiver or argument. The slice brief asked
that a project class's own `each` returning something else not be read as a self-returner, and that a method whose
return differs by form be handled per form, recording the alias when unsure. The alias floor's scan and the callee
write census both read the AST alone, with no receiver type, so the first rule cannot be honoured without making the
scan type-aware.

## Options and trade-offs

- Read the names on any receiver, block form separate (taken). No false positive is possible from it: an alias that
  does not exist only floors more. Cost: a project class whose `each` answers a new literal loses that literal's
  precision after a shape mutator on the receiver (`b = box.each { }; box.push(1)` floors `b`), and `+@` on a frozen
  String floors the receiver.
- Make the scan type-aware (record the receiver class at each link). Precise, but it changes the floor's per-body
  scan, which is memoised without types, and is S1's (#3559) projection work rather than DF's.
- Take only the issue's named list. Leaves the String iterators, `to_str`, `each_cons`, `each_entry`,
  `reverse_each`, `deconstruct`, `each_with_object`'s memo and `tally` as the same false positive, which the oracle
  finds today.

## Decision

The table is the oracle's answer, not a hand list: every non-mutating form of a public Array, Hash, Set or String
method (own or inherited) whose result is `equal?` to its receiver, on a populated and an empty receiver, with and
without a block. It includes `capitalize` and `scrub!`, which answer the receiver on an empty or valid String. A name
that answers the receiver only with a block is read only with a block or block argument. The precedent is the alias
floor's own `to_a` / `to_h` / `to_s`, which have always been read by name on any receiver.

## To undo

Drop names from `CalleeWriteCensus::RECEIVER_RESULTS` / `ARGUMENT_RESULTS`; the oracle spec then names each dropped
form Ruby answers the receiver from, and the integration fixtures in
`spec/integration/receiver_and_argument_results_spec.rb` report again. The project-`each` precision pin in that file
flips when the scan learns the receiver's class.
