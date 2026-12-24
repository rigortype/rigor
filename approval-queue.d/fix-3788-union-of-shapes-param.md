# A union parameter is passed over by the catch-all contest only when every member is a tuple or record

- **PR:** [#4236](https://github.com/rigortype/rigor/pull/4236)
- **Issue:** [#3788](https://github.com/rigortype/rigor/issues/3788)
- **Class:** open-choice
- **Precedent:** none — sets one
- **Decided:** 2026-12-25

## Background

The issue's acceptance said to skip a union parameter that has *any* tuple or record member when
deciding whether an earlier overload contests a catch-all. A mixed union such as
`[Integer] | Integer` must keep contesting through its class member, so the acceptance text could not
be taken as written.

## Options and trade-offs

- **Any member** (the acceptance text): `[Integer] | Integer` with an `Object` argument answers the
  catch-all alone, an answer that is precise and wrong.
- **Every member**: a mixed union is left exactly as it is today.

## Decision

Every member. The independent review confirmed it with a mutant that changes `all?` to `any?`.

## To undo

Change `all?` to `any?` in `shapes_only?` and flip the pin "contests with an earlier union of a tuple
and a class the argument is wider than".
