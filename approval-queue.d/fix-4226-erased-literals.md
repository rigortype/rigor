# A lookup by an element the file shows to be a key is not reported, and the erased type stays

- **PR:** [#4271](https://github.com/rigortype/rigor/pull/4271)
- **Issue:** [#4226](https://github.com/rigortype/rigor/issues/4226)
- **Class:** open-choice
- **Precedent:** [ADR-5](../docs/adr/5-robustness-principle.md)
- **Decided:** 2027-01-01

## Background

`ops.each_with_object([]) { |op, acc| acc << op }` turns `ops` from `Array[:add | :sub]` into `Array[Symbol]`: Rigor
counts a mutation through any name the block binds as one of an element. A later `l = BOTH[op]; l.upcase` then
reported a possible `nil`, although `BOTH` has both keys. The issue asks for the literals to stay.

## Options and trade-offs

- **Keep the literals where the block provably cannot reach the receiver.** This was built twice. A kept literal
  shape feeds every rule, so each route by which Ruby grows the receiver that the proof missed produced a new false
  always-falsey report. Two reviews each found more routes.
- **Keep the erased type, and carry the former one beside it as a mark.** This was built once. It covers copies and
  branches, but to carry the mark it types an expression a second time while the file is being analyzed. A review
  found two ways in which that second typing changed other results and added false reports.
- **Keep the erased type, and ask only when the report is about to be made.** The rule reads the elements off the
  file's syntax and stays silent on a proof that nothing changed the array. Nothing is typed a second time and nothing
  is stored in a scope, so no type and no other report can change. It covers fewer shapes: a copy of the element, a
  lookup in a Hash that is not a frozen constant of the file, and String elements still report.

## Decision

The third option. `call.possible-nil-receiver` already withholds a report this way for a `key?` guard (#1703). The
literal type is deliberately not restored: `ops` still reads `Array[Symbol]` after the block, although the issue asks
for `Array[:add | :sub]`. What the issue reports, the false `nil`, is gone.

A first version trusted the type recorded at the array's first read. A review found ordinary programs of one file that
it wrongly passed: a second name for the array, a subclass, a delegator, a loop body typed once, a Hash changed under
another name. So the proof was made narrower rather than given a case for each: it reads literals off the syntax of
every write, and declines on whatever else holds or names the array.

A true report can be lost where the array is changed, or the constant is written again, by another file, where the file
computes the name of its reader without interpolation and keeps it in a variable, where a macro of another file or
`inject` is given that name as an interpolated string outside a class body, where a class of another file has a `map`
that answers other elements, where an object is made without `initialize`, or where a project has its own version of a
core method.

The rule does not ask whether a block erased anything. `ops = list.map { |s| s == "+" ? :add : :sub }` with a `list` of
no known type was reported without such a block too, and no longer is.

A comment that disabled the withheld report is then unused, and `suppression.unused` says so.

## To undo

Revert the merge. To restore the reports alone, delete the `erased_key_lookup` line from
`NilReceiver.nil_receiver_withheld?`: nothing else asks `Inference::ErasedKeyLookup`.
