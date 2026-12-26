# The two names a slice read is spelled with are recorded in the object-effects ratchet as a list over another vocabulary

- **PR:** [#4370](https://github.com/rigortype/rigor/pull/4370)
- **Issue:** [#4367](https://github.com/rigortype/rigor/issues/4367)
- **Class:** gate-row
- **Precedent:** [#3717](https://github.com/rigortype/rigor/pull/3717)
- **Decided:** 2026-12-26

## Background

`Inference::UnknownLengthSlice.shaped?` asks whether a call is spelled `[]` or `slice`. The ADR-135 I3 ratchet (`spec/rigor/effects/object_effects_ratchet_spec.rb`) counts every list of selectors in `lib/` that shares names with the object-effects table, so the literal list counts.

## Options and trade-offs

- **Add a row with a reason.** One more allowlisted site, which the gate keeps visible.
- **Compare the two names one by one.** The ratchet does not see it, and it needs a RuboCop disable. A later author could copy the form to hide a real effects list.
- **Move the list into the object-effects table.** The table says what a call does to its receiver; which writes take a mark is another question.

## Decision

Add the row, with its own reason `SLICE_READ`. This is the form [#4214](https://github.com/rigortype/rigor/pull/4214) used for its row, and #3717 introduced the ratchet with rows of this kind.

## To undo

Delete the row and the reason from `spec/support/object_effects_ratchet_rows.rb` together with the list in `shaped?`.
