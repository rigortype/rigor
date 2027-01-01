# The ADR-135 ratchet records `ReflectiveCall::ENUMERATOR_MAKERS` as no effects list

- **PR:** [#4271](https://github.com/rigortype/rigor/pull/4271)
- **Issue:** [#4226](https://github.com/rigortype/rigor/issues/4226)
- **Class:** gate-row
- **Precedent:** [#3717](https://github.com/rigortype/rigor/pull/3717)
- **Decided:** 2027-01-01

## Background

`pr.enum_for(name).each { }` calls the method `name` names, so `Source::ReflectiveCall.reaches_by_name?` has to know
`enum_for` and `to_enum`. The object-effects table has a row for each, and `object_effects_ratchet_spec.rb` counts any
list of two of its selectors.

## Options and trade-offs

- **Record the list with a reason.** The seam's `INVOKERS`, `MIXERS` and `MODULE_EVALUATORS` have such a row.
- **Project it from the table.** The seam is syntax-only and would then load the effects table for two names.
- **Leave the two selectors out.** A report that Ruby proves true could then be lost within one file.

## Decision

Record the row with the reason `NAMED_ENUMERATION`. The list says which calls take a method's name, not what they do to
their receiver. #3717, ratified on 2026-12-08, introduced the ratchet with rows of this kind.

The entry first named issue #4367 as its precedent, whose own row was still waiting in this queue. The gate compared PR
numbers only and let it pass; it now takes no issue as a precedent.

## To undo

Delete `ENUMERATOR_MAKERS` from `lib/rigor/source/reflective_call.rb`, and the row and the reason from
`spec/support/object_effects_ratchet_rows.rb`.
