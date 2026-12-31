# With an `untyped` argument, a block parameter is bound only where the old selection and ADR-140's walk agree

- **PR:** [#3994](https://github.com/rigortype/rigor/pull/3994)
- **Issue:** [#2823](https://github.com/rigortype/rigor/issues/2823)
- **Class:** open-choice
- **Precedent:** [ADR-140](../docs/adr/140-overload-selection-by-reach.md)
- **Decided:** 2026-12-31

## Background

The block-parameter probe used to type a block's parameters from the overload its selection took, so an `untyped`
argument bound the first overload's and a correct program was reported (#2823). ADR-140's walk was to read the call
instead. Review found correct programs that the walk's own choice reported, and then correct programs that withholding
reported on calls with typed arguments. So the walk only withholds, and only on a call with an `untyped` argument
(ADR-140's amendment 2026-12-31). Every other call binds as on `master`.

## Options and trade-offs

- **Withhold where an argument is `untyped`.** It fixes #2823 for those calls. It loses bindings there, and an untyped
  parameter can draw a report of its own (a `nil` test on it keeps both branches).
- **Withhold on every call.** It also corrects typed arguments beside an `(untyped)`-like overload, and reported correct
  programs through the untyped parameter.
- **Let the walk choose.** It types more blocks and follows Ruby's declared order, and it reported four correct programs,
  listed in the amendment as what it must answer first.

## Decision

The first. The bindings lost are accepted. `dispatch_answer_census.rb --classify`'s block-parameter cells are not
re-measured. The precedent is ADR-140's own: an undecided overload binds nothing in another's place.

## To undo

Bind `walked_block_params` alone in `BlockProbe#extract_block_param_types`
(`lib/rigor/inference/method_dispatcher/rbs_dispatch/block_probe.rb`), and first answer the four programs of
`block_probe_withholds_spec.rb`.
