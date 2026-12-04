# An intersection receiver, not only a union one, is split first for an intersection argument

- **PR:** [#3695](https://github.com/rigortype/rigor/pull/3695)
- **Issue:** [#3515](https://github.com/rigortype/rigor/issues/3515)
- **Class:** open-choice
- **Precedent:** none — sets one
- **Decided:** 2026-12-05

## Background

Issue #3515 names a union receiver: `Integer | non-empty-lowercase-string` answered `no` for
`non-empty-lowercase-string`, because acceptance split the intersection argument before the union.
Its acceptance criterion also asks that a union holding a supertype of the intersection accept it.
When that supertype is itself an intersection (`non-empty-lowercase-string` against
`lowercase-string & non-empty-string & numeric-string`), the union's member is an intersection
receiver, which answered `no` by the same ordering.

## Options and trade-offs

- Split only a union receiver first. Smallest change; leaves the supertype case `no`, and the
  criterion unmet for an intersection supertype.
- Split a union or an intersection receiver first (taken). Covers the criterion. Like the union
  case, it only adds a sufficient condition, so no answer moves down.

## Decision

Both compound receivers. No earlier decision fits; the issue's own criterion ("holds a supertype of it") requires it, and the change is monotone: the
existing member-by-member reading is kept and the stronger answer wins.

## To undo

Narrow `compound?` in `lib/rigor/inference/acceptance.rb` to `Type::Union`; the examples "is
accepted by a union holding a supertype of it" and "is accepted by an intersection that holds it"
in `spec/rigor/inference/acceptance_spec.rb` then fail and go with it.
