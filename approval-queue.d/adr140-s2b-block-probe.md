# A block parameter is bound only where the old selection and ADR-140's walk agree, so some bindings are lost

- **PR:** [#3994](https://github.com/rigortype/rigor/pull/3994)
- **Issue:** [#2823](https://github.com/rigortype/rigor/issues/2823)
- **Class:** open-choice
- **Precedent:** [ADR-140](../docs/adr/140-overload-selection-by-reach.md)
- **Decided:** 2026-12-13

## Background

The block-parameter probe used to type a block's parameters from the overload its selection took, so an `untyped`
argument bound the first overload's and a correct program was reported (#2823). ADR-140's walk was to read the call
instead. Five review rounds found correct programs that its own choice reported: a parameter bound from overloads that
were only undecided once the others were dropped, and a first proven overload beating a later strict one. So the walk now
only withholds: the probe binds the selection's answer where the walk gives the same one, and nothing otherwise
(ADR-140's amendment 2026-12-31). Against `master` it adds no block parameter.

## Options and trade-offs

- **Ship the walk as a withholding check.** It fixes #2823 and costs bindings `master` had where the walk disagrees. It
  adds no finding to any program.
- **Let the walk choose.** It types more blocks and follows Ruby's declared order, and it reported four correct programs.
  The four are listed in the amendment as what the walk must answer first.

## Decision

The first. The bindings lost are accepted: `dispatch_answer_census.rb --classify`'s block-parameter cells are not re-measured
after this change. Before it, against `master` at `853623248`, the walk lost twelve core block parameters (nine `scan`,
two `Dir.chdir` with a `T.nilable(String)` and one `Class.new(base)`), which this keeps lost, and no cell lost a precise
return type on an overloaded method. A block parameter no longer types, so a wrong call on it is not reported, after
`zip` or `product` with an untyped argument, after `max(nil)`, `min(nil)` or `StringIO.open(nil)`, after `scan` or
`File.open` where an `untyped` or `nil`-able argument splits the overloads, and wherever one overload names a standard
library, gem or project class.

The precedent is ADR-140's own: an undecided overload binds nothing in another's place.

## To undo

Bind `walked_block_params` alone in `BlockProbe#extract_block_param_types`
(`lib/rigor/inference/method_dispatcher/rbs_dispatch/block_probe.rb`), and first answer the four programs of
`block_probe_withholds_spec.rb`.
