# A lookup that may miss only because a block erased its key's literals is not reported, and the erased type stays

- **PR:** [#4271](https://github.com/rigortype/rigor/pull/4271)
- **Issue:** [#4226](https://github.com/rigortype/rigor/issues/4226)
- **Class:** open-choice
- **Precedent:** [ADR-101](../docs/adr/101-optimistic-carrier-branch-elision.md)
- **Decided:** 2026-12-31

## Background

`ops.each_with_object([]) { |op, acc| acc << op }` turns `ops` from `Array[:add | :sub]` into `Array[Symbol]`: Rigor
counts a mutation through any name the block binds as one of an element. A later `l = BOTH[op]; l.upcase` then
reported a possible `nil`, although `BOTH` has both keys. The issue asks for the literals to stay.

## Options and trade-offs

- **Keep the literals where the block provably cannot reach the receiver.** This was built twice. A kept literal
  shape feeds every rule, so each route by which Ruby grows the receiver that the proof missed (an alias, a refined
  `<<`, a project `Symbol#to_s`) produced a new false always-falsey report. Two reviews each found more routes.
- **Mark the receiver and let every value computed from it silence the rule.** This adds no report, but it also
  silences a key that the Hash really lacks for one of the elements.
- **Keep the erased type, and keep the former type beside it for one question.** `call.possible-nil-receiver` asks
  whether the value would hold `nil` had the literals stayed, and declines only when it would not. No type changes, so
  no report can be added. The cost is a second typing of the writes and blocks that read a marked variable, and a true
  report lost where Ruby does change the collection by a route Rigor does not see.

## Decision

The third option. It cannot add a false report, so the condition for keeping the former type may be a short syntactic
one: the elements are immutable, or the block mutates through its memo parameter alone. The literal type itself is
deliberately not restored: `ops` still reads `Array[Symbol]` after the block, although the issue asks for
`Array[:add | :sub]`. What the issue reports, the false `nil`, is gone. As in ADR-101, a doubt
silences a report while the type stands. The precedent differs in that its mark says the type may be too narrow; here
the type is known to be wider than need be.

## To undo

Delete the `ErasedLiterals.rules_out_nil?` line from `NilReceiver.nil_receiver_withheld?`. The marks then have no
reader, and `ErasedLiterals` can go with its callers. The "reports nothing" examples of
`spec/integration/erased_literals_doubt_spec.rb` fail; the others pass with or without the marks.
