# The tests an `elsif` chain may use are recorded in the object-effects ratchet as a narrowing predicate list

- **PR:** [#4214](https://github.com/rigortype/rigor/pull/4214)
- **Issue:** [#4207](https://github.com/rigortype/rigor/issues/4207)
- **Class:** gate-row
- **Precedent:** [#3717](https://github.com/rigortype/rigor/pull/3717)
- **Decided:** 2026-12-24

## Background

`Inference::UnmatchedCase::TESTS` lists the calls that test a variable against a value or a class (`==`, `===`, `is_a?`,
`nil?` and so on). The ADR-135 I3 ratchet (`spec/rigor/effects/object_effects_ratchet_spec.rb`) counts every list of
selectors in `lib/` that shares names with the object-effects table, so the full CI failed with
`rigor/inference/unmatched_case.rb#TESTS: pinned nil, scanned 1`.

## Options and trade-offs

- **Add a row with the gate's `PREDICATE` reason**, which reads "class, nil and emptiness tests every object answers: a
  narrowing rule, not an effect". One more allowlisted site.
- **Move the list into the object-effects table.** The table says what a call does to its receiver; which calls test a
  value is another question, so the row would not belong there.

## Decision

Add the row. #3717 introduced the ratchet with rows of this reason for `narrowing.rb`'s class and nil predicates, the
same vocabulary for the same purpose.

## To undo

Delete the `rigor/inference/unmatched_case.rb#TESTS` row from `spec/support/object_effects_ratchet_rows.rb` together with
the constant.
