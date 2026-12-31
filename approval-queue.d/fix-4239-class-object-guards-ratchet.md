# The class guard takes a row in the object-effects ratchet and one in the reflective-spelling ratchet

- **PR:** [#4342](https://github.com/rigortype/rigor/pull/4342)
- **Issue:** [#4360](https://github.com/rigortype/rigor/issues/4360)
- **Class:** gate-row
- **Precedent:** [#3717](https://github.com/rigortype/rigor/pull/3717)
- **Decided:** 2027-01-01

## Background

`spec/rigor/effects/object_effects_ratchet_spec.rb` fails when `lib/` spells a new list of selectors that the
object-effects table also has rows for. The rule for `k == K` lists the comparisons it reads, `==`, `!=`, `equal?` and
`eql?`, with the methods that answer each one.

`spec/rigor/source/reflective_spelling_ratchet_spec.rb` fails when `lib/` writes a new `:method` outside the seam. The
rule records that no file defines the comparison yet, with `DependencyRecorder.read_missing(:method, …)`. That `:method`
is the kind of a dependency row and not a reflective call.

## Options and trade-offs

- Pin the list with the reason `EQUALITY`, which the ratchet already gives to the comparison lists in `narrowing.rb` and
  `optimistic_origin.rb`. The total of lists still to move into the table does not change.
- Spell the comparisons in a form the scan does not count. It hides the list and makes the code worse.
- Read them from the object-effects table. The table says what a call does to its receiver, and a comparison does
  nothing to it.
- For the `:method`, pin it with the reason `DEPENDENCY_KIND`, as `source_arity.rb#settle_by_definitions` has for the same
  call. The totals of real reflective sites (140, 35 and 2) do not change.

## Decision

The first, and the pin with `DEPENDENCY_KIND`. The list decides which calls are guards and says nothing about effects. The row is
`"rigor/inference/narrowing/class_object_equality.rb#ANSWERING" => [1, EQUALITY]`, and the other one is
`"rigor/inference/narrowing/class_object_equality.rb#record_absence" => [{ reader: 1 }, DEPENDENCY_KIND]`.

## To undo

Remove both rows together with `lib/rigor/inference/narrowing/class_object_equality.rb`.
