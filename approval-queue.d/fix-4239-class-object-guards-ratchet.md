# The comparisons a class guard reads take a row of their own in the object-effects ratchet

- **PR:** [#4342](https://github.com/rigortype/rigor/pull/4342)
- **Issue:** [#4360](https://github.com/rigortype/rigor/issues/4360)
- **Class:** gate-row
- **Precedent:** [#3717](https://github.com/rigortype/rigor/pull/3717)
- **Decided:** 2027-01-01

## Background

`spec/rigor/effects/object_effects_ratchet_spec.rb` fails when `lib/` spells a new list of selectors that the
object-effects table also has rows for. The rule for `k == K` lists the comparisons it reads, `==`, `!=`, `equal?` and
`eql?`, with the methods that answer each one.

## Options and trade-offs

- Pin the list with the reason `EQUALITY`, which the ratchet already gives to the comparison lists in `narrowing.rb` and
  `optimistic_origin.rb`. The total of lists still to move into the table does not change.
- Spell the comparisons in a form the scan does not count. It hides the list and makes the code worse.
- Read them from the object-effects table. The table says what a call does to its receiver, and a comparison does
  nothing to it.

## Decision

The first. The list decides which calls are guards and says nothing about effects. The row is
`"rigor/inference/narrowing/class_object_equality.rb#ANSWERING" => [1, EQUALITY]`.

## To undo

Remove the row together with `lib/rigor/inference/narrowing/class_object_equality.rb`.
