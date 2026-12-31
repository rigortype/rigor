# An `ensure` clause keeps the types of the normal exit, and only constant-condition reports on what the `begin` may have moved are withheld

- **PR:** [#4350](https://github.com/rigortype/rigor/pull/4350)
- **Issue:** [#3106](https://github.com/rigortype/rigor/issues/3106)
- **Class:** open-choice
- **Precedent:** [ADR-101](../docs/adr/101-optimistic-carrier-branch-elision.md)
- **Decided:** 2026-12-26

## Background

Rigor checks an `ensure` clause under the scope the `begin` has when it finishes. Ruby also runs the clause after the
`begin` raised or jumped, when a value may still be the old one:

```ruby
h[:k] ||= 0
begin
  may_raise
  h[:k] += 1
ensure
  puts "zero" if h[:k] == 0 # was reported as always false; Ruby prints it when `may_raise` raises
end
```

The same wrong report came after a `break` or `next` in the clause. A design for this existed:
[ADR-139](../docs/adr/139-control-flow-edges-from-source-scopes.md)'s slice E3 lets the clause start from
`Dynamic[top]` for everything that moved. This entry decides against using it for this issue.

## Options and trade-offs

- **Floor what moved to `Dynamic[top]`** (slice E3). It was built, and rebuilt twice after reviews. An unknown value
  opens the other arm of every test on it, so `note = "state #{@state}" if @state; note.upcase` in a clause began to
  report a possible `nil`, although `@state` is always a String. Over the probe programs of two reviews and of the
  author, it removed 107 false constant-condition reports. It also added 112 reports and lost 93 true
  undefined-method or possible-`nil` reports. It needed three refinements of ADR-139's rule R2.
- **Keep the type and withhold the report.** What the `begin` may have moved is marked, and only
  `flow.always-truthy-condition` and `flow.unreachable-clause` read the mark, as
  [#4353](https://github.com/rigortype/rigor/pull/4353) does for slots. Over the same programs, the two pull requests
  together remove 74 false reports, add none, and lose no true report of another rule. They also lose 102
  constant-condition reports that one run of the programs did not contradict; the floor lost 171 of those. The other
  33 false constant-condition reports the floor removed stay, as on `master`; none of them is in an `ensure` clause.

## Decision

Keep the type and withhold the report. Reporting on correct code is the cost this project weighs heaviest, and this
option cannot add a report, since it changes no type. Its rule may therefore over-approximate: a binding is marked when
the `begin` writes it anywhere, when it differs between the start and the end of the `begin`, or when the `begin` calls
something and the program also gives the name another value.

The wrong reports are withheld; the types are not corrected. ADR-139 stays as it is, and slice E3 stays in its plan.
The types in the clause are still those of the normal exit, so four rows of the edge matrix
(`ensure_raised_before_write/ivar_set`, `/cvar`, `/global` and `/slot_op`) stay `stale`, and
[#3106](https://github.com/rigortype/rigor/issues/3106) stays open for them.

A `begin` used as an operand (`report(begin … ensure … end)`) is left as it was. Its `ensure` clause is mostly typed from
the scope around the `begin`. Handing it the marked scope changed its types and added reports on correct code, so its
false reports stay until [#4037](https://github.com/rigortype/rigor/issues/4037).

## To undo

Revert the pull request: `#enter_raised_clause` goes back to `#widen_clause_entry`, and `ensure_entry_doubt.rb` and its
calls in `statement_evaluator.rb` and `scope_indexer.rb` go. In `report_doubt.rb` the rows for class variables and
globals and `.fact_ref` then have no writer and can go too. To take slice E3 later instead, floor what
`EnsureEntryDoubt.mark` marks; the examples of "a test on what may have moved" in
`spec/rigor/inference/ensure_entry_doubt_spec.rb` then fail with the reports named above.
