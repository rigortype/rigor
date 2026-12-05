# The receiver results keep extend through Kernel's own rows and drop scrub!, rather than drop both or take every self-returning writer

- **PR:** [#3744](https://github.com/rigortype/rigor/pull/3744)
- **Issue:** [#3719](https://github.com/rigortype/rigor/issues/3719)
- **Class:** open-choice
- **Precedent:** [ADR-135](../docs/adr/135-mutable-value-floor.md)
- **Decided:** 2026-12-05

## Background

135-S1 recorded `CalleeWriteCensus::RECEIVER_RESULTS` adding `extend` and `scrub!` as `plus:` rows: its query takes
the calls that read their receiver and answer it, and both write. #3719 asks 135-S2 to settle every such
disagreement. CRuby answers the receiver from both (`o.extend(M).equal?(o)`, `s.scrub!.equal?(s)`), so the list's
reading of their results is right and the query's is the narrow one. The list feeds the alias floor's may-alias walk
(`AliasMutationFloor.each_may_be`), by name and on any receiver.

## Options and trade-offs

- Drop both, as the query alone answers. CRuby refutes it: each answers its receiver, so an alias through the result
  would no longer floor the receiver. More confident, and wrong.
- Take every row whose result may be `self`, whatever it writes. Faithful to the rows, but it adds 51 names (and 9
  block forms) read by name on any receiver: `merge` (a fresh Hash, Set's receiver), `delete` (an element, Set's
  receiver), `<<`, `push`, `concat`. `opts = defaults.merge(o); opts[:k] = 1` would floor `defaults`. A wide
  precision loss for a soundness gain the mutator tables already give where the receiver is a modelled carrier.
- Keep the query's rule, a writer of Array, Hash, Set or String is left to its mutator table, which widens the
  receiver at the call, and read Kernel's own self-returners whatever they write, since Kernel has no mutator
  table. `extend` stays by its row; `scrub!` goes. `scrub!` is in `StringMutation::MUTATORS`, which widens its
  receiver to `String` at the call, so an alias through its result has no fact left to stale; #3540's identity
  oracle read it as a reader only because no sample held an invalid byte, and the oracle now draws one.

## Decision

The third. It removes both `plus:` rows, changes no answer the matrix can observe (`correction-3719-extend-result-alias`
and `correction-3719-scrub-result-alias` pin both), and adds a `sources:` form to a group of a projection, as
`indexed` projections already have. The broader reading is filed for the coordinator rather than taken here.

## To undo

Restore the `plus:` rows in `data/effects/object_effects.yml`'s `receiver_results`, drop the correction in
`spec/fixtures/object_effects/corrections.yml`, and the invalid-byte sample of
`spec/rigor/inference/callee_write_census_receiver_results_spec.rb`.
