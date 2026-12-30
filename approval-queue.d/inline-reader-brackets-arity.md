# The inline reader's `[]` on a Data or Struct class checks argument types but not their count

- **PR:** [#4434](https://github.com/rigortype/rigor/pull/4434)
- **Issue:** [#4298](https://github.com/rigortype/rigor/issues/4298)
- **Class:** open-choice
- **Precedent:** none — sets one
- **Decided:** 2026-12-30

## Background

The issue asks that argument checks on `[]` match those on `new`. A project may redefine `self.[]` with a block `def`, `class << self` or `extend`. A generated declaration without the inferred-signature marker then reports a wrong argument count on a correct program, and the marker turns the count check off.

## Options and trade-offs

- Declare `[]` with the marker: no report on a redefined `[]`; a wrong argument count on the generated `[]` is not reported.
- Declare `[]` without it: counts are checked as for `new`, and a correct program that redefines `[]` is reported.
- Skip the declaration when the class is seen to redefine `[]`: the reader would have to find every way of defining a singleton method, and a missed one is a false report.

## Decision

The marker stays, because a false report on a correct program costs more than a missed count. Argument types are still checked against the types a `sig/` declaration gives `new`.

## To undo

Drop the marker annotation from the alias in the reader's `constructor_methods`, and the matching skip in `tool/inline_reader_diff.rb`.
